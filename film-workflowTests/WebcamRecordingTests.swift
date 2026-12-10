import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import SwiftData
import Testing
import VideoEditorCore
@testable import film_workflow

// MARK: - Mock UVC Transport & Mock Adapter

private nonisolated final class MockUVCTransport: UVCDeviceTransport, @unchecked Sendable {
    private let lock = NSLock()
    var matchInfo: UVCMatchInfo?
    var openError: Error?
    var writeError: Error?

    var supportsRelativePanTilt = true
    var supportsAbsolutePanTilt = true
    var supportsZoom = true

    var panMin: Int32 = -522_000
    var panMax: Int32 = 522_000
    var panRes: Int32 = 3_600
    var panDef: Int32 = 0
    var panCur: Int32 = 0

    var tiltMin: Int32 = -324_000
    var tiltMax: Int32 = 360_000
    var tiltRes: Int32 = 3_600
    var tiltDef: Int32 = 0
    var tiltCur: Int32 = 0

    var zoomMin: UInt16 = 100
    var zoomMax: UInt16 = 400
    var zoomRes: UInt16 = 10
    var zoomCur: UInt16 = 100

    private(set) var writeLog: [(selector: UInt8, payload: [UInt8])] = []
    private(set) var closeCount = 0

    func open(identity: USBDeviceIdentity, deviceName: String) throws -> UVCMatchInfo {
        lock.lock(); defer { lock.unlock() }
        if let openError { throw openError }
        let info = UVCMatchInfo(
            vendorID: identity.vendorID ?? CameraAdapterRegistry.insta360VendorID,
            productID: identity.productID ?? 0x4C04,
            locationID: identity.locationID ?? 0x1420_0000,
            firmwareVersion: "1.02",
            productName: deviceName,
            videoControlInterfaceNumber: 0
        )
        matchInfo = info
        return info
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        closeCount += 1
        matchInfo = nil
    }

    func controlRequest(request: UInt8, selector: UInt8, unitID: UInt8, data: inout [UInt8], isRead: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        if !isRead, let writeError { throw writeError }

        switch selector {
        case UVCControlConstants.ctPanTiltRelativeControl:
            guard supportsRelativePanTilt else { throw CameraControlError.unsupported("Relative pan/tilt unsupported") }
            if request == UVCControlConstants.getInfo {
                data = [0x03]
            } else if request == UVCControlConstants.setCur {
                writeLog.append((selector, data))
            }

        case UVCControlConstants.ctPanTiltAbsoluteControl:
            guard supportsAbsolutePanTilt else { throw CameraControlError.unsupported("Absolute pan/tilt unsupported") }
            switch request {
            case UVCControlConstants.getInfo:
                data = [0x03]
            case UVCControlConstants.getMin:
                data = encodePanTilt(panMin, tiltMin)
            case UVCControlConstants.getMax:
                data = encodePanTilt(panMax, tiltMax)
            case UVCControlConstants.getRes:
                data = encodePanTilt(panRes, tiltRes)
            case UVCControlConstants.getDef:
                data = encodePanTilt(panDef, tiltDef)
            case UVCControlConstants.getCur:
                data = encodePanTilt(panCur, tiltCur)
            case UVCControlConstants.setCur:
                if data.count == 8 {
                    panCur = decodeInt32(data, offset: 0)
                    tiltCur = decodeInt32(data, offset: 4)
                }
                writeLog.append((selector, data))
            default:
                break
            }

        case UVCControlConstants.ctZoomAbsoluteControl:
            guard supportsZoom else { throw CameraControlError.unsupported("Zoom unsupported") }
            switch request {
            case UVCControlConstants.getInfo:
                data = [0x03]
            case UVCControlConstants.getMin:
                data = encodeUInt16(zoomMin)
            case UVCControlConstants.getMax:
                data = encodeUInt16(zoomMax)
            case UVCControlConstants.getRes:
                data = encodeUInt16(zoomRes)
            case UVCControlConstants.getCur:
                data = encodeUInt16(zoomCur)
            case UVCControlConstants.setCur:
                if data.count == 2 {
                    zoomCur = UInt16(data[0]) | (UInt16(data[1]) << 8)
                }
                writeLog.append((selector, data))
            default:
                break
            }

        default:
            throw CameraControlError.unsupported("Unknown selector \(selector)")
        }
    }

    private func encodePanTilt(_ pan: Int32, _ tilt: Int32) -> [UInt8] {
        let p = pan.littleEndian, t = tilt.littleEndian
        return [
            UInt8(truncatingIfNeeded: p), UInt8(truncatingIfNeeded: p >> 8),
            UInt8(truncatingIfNeeded: p >> 16), UInt8(truncatingIfNeeded: p >> 24),
            UInt8(truncatingIfNeeded: t), UInt8(truncatingIfNeeded: t >> 8),
            UInt8(truncatingIfNeeded: t >> 16), UInt8(truncatingIfNeeded: t >> 24)
        ]
    }

    private func decodeInt32(_ bytes: [UInt8], offset: Int) -> Int32 {
        let raw = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
        return Int32(bitPattern: raw)
    }

    private func encodeUInt16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }
}

private nonisolated final class StubCameraAdapter: CameraControlAdapter, @unchecked Sendable {
    let deviceID: String
    let deviceName: String
    private let lock = NSLock()
    var capabilities: CameraControlCapabilities
    var builtInTrackingState: BuiltInTrackingState
    var nextError: Error?

    private(set) var events: [String] = []
    private(set) var nudges: [(pan: Double, tilt: Double)] = []
    private(set) var stopCount = 0
    private(set) var detachCount = 0
    private(set) var cancelCount = 0

    init(
        deviceID: String,
        deviceName: String,
        capabilities: CameraControlCapabilities,
        builtInTrackingState: BuiltInTrackingState = .unchecked
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.capabilities = capabilities
        self.builtInTrackingState = builtInTrackingState
    }

    func attach() async throws -> CameraControlCapabilities {
        lock.withLock { events.append("attach") }
        return capabilities
    }

    func detach() async {
        lock.withLock {
            detachCount += 1
            events.append("detach")
        }
    }

    func readSettings() async throws -> CameraReadableSettings {
        CameraReadableSettings(pan: 0, tilt: 0, zoom: 1.0, builtInTracking: builtInTrackingState)
    }

    func startMove(direction: CameraMoveDirection, speed: Double) async throws {
        try lock.withLock {
            if let err = nextError { nextError = nil; throw err }
            events.append("startMove:\(direction.rawValue)")
        }
    }

    func nudge(panDelta: Double, tiltDelta: Double) async throws {
        try lock.withLock {
            if let err = nextError { nextError = nil; throw err }
            nudges.append((panDelta, tiltDelta))
            events.append("nudge")
        }
    }

    func stopMovement() async throws {
        lock.withLock {
            stopCount += 1
            events.append("stop")
        }
    }

    func center() async throws {
        try lock.withLock {
            if let err = nextError { nextError = nil; throw err }
            events.append("center")
        }
    }

    func setZoom(_ value: Double) async throws {
        try lock.withLock {
            if let err = nextError { nextError = nil; throw err }
            events.append("zoom:\(value)")
        }
    }

    func setBuiltInTracking(enabled: Bool) async throws {
        try lock.withLock {
            if let err = nextError { nextError = nil; throw err }
            builtInTrackingState = enabled ? .active : .inactive
            events.append("builtIn:\(enabled)")
        }
    }

    func readBuiltInTrackingState() async -> BuiltInTrackingState {
        lock.withLock { builtInTrackingState }
    }

    func cancelPendingCommands() async {
        lock.withLock {
            cancelCount += 1
            events.append("cancel")
        }
    }

    func trialLog() async -> [CameraHardwareTrialEntry] { [] }
}

// MARK: - Tests

@MainActor @Suite("Webcam recording, camera adapters, and person follow", .serialized)
struct WebcamRecordingTests {
    @Test func legacySettingsDecodeUnchangedAndWebcamSettingsRoundTrip() throws {
        // Legacy screen settings payload with no webcam fields decodes as existing screen behavior.
        var legacy = RecordingSettings()
        legacy.sourceKind = .display
        legacy.sourceID = "display-1"
        legacy.fps = 60
        var dict = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        for key in ["webcamCameraID", "webcamCameraName", "webcamMicrophoneID", "webcamMicrophoneName", "webcamFormat", "previewMirrored"] {
            dict.removeValue(forKey: key)
        }
        let decodedLegacy = try JSONDecoder().decode(RecordingSettings.self, from: JSONSerialization.data(withJSONObject: dict))
        #expect(!decodedLegacy.isWebcam)
        #expect(decodedLegacy.sourceKind == .display)
        #expect(decodedLegacy.sourceID == "display-1")
        #expect(decodedLegacy.webcamCameraID == nil)
        #expect(decodedLegacy.webcamMicrophoneID == nil)
        #expect(decodedLegacy.previewMirrored == false)

        // Webcam settings save mode, independent camera & mic, format, and mirroring.
        var webcam = RecordingSettings()
        webcam.sourceKind = .webcam
        webcam.setWebcamCamera(id: "0x142000002e1a4c04", name: "Insta360 Link 2 Pro")
        webcam.setWebcamMicrophone(id: "usb-mic-1", name: "Shure MV7")
        webcam.webcamFormat = CameraCaptureFormat(width: 3840, height: 2160, fps: 30)
        webcam.previewMirrored = true
        let roundTripped = try JSONDecoder().decode(RecordingSettings.self, from: JSONEncoder().encode(webcam))
        #expect(roundTripped.isWebcam)
        #expect(roundTripped.effectiveWebcamCameraID == "0x142000002e1a4c04")
        #expect(roundTripped.webcamCameraName == "Insta360 Link 2 Pro")
        #expect(roundTripped.effectiveWebcamMicrophoneID == "usb-mic-1")
        #expect(roundTripped.webcamMicrophoneName == "Shure MV7")
        #expect(roundTripped.webcamFormat == CameraCaptureFormat(width: 3840, height: 2160, fps: 30))
        #expect(roundTripped.previewMirrored == true)
    }

    @Test func webcamPermissionsSkipScreenAndInputAndPermitSilentRecordingWhenMicDenied() {
        var granted: Set<RecordingPermission> = []
        var denied: Set<RecordingPermission> = []
        let permissions = RecordingPermissions(probe: { granted }, deniedProbe: { denied })

        var settings = RecordingSettings()
        settings.sourceKind = .webcam
        settings.setWebcamCamera(id: "cam-1", name: "Insta360 Link 2 Pro")
        settings.setWebcamMicrophone(id: "mic-1", name: "Desk Mic")

        // Screen Recording & Input Monitoring are NEVER required in Webcam mode.
        let requiredWithMic = RecordingPermissions.required(for: settings, replay: false)
        #expect(requiredWithMic == [.camera, .microphone])
        #expect(!requiredWithMic.contains(.screen))
        #expect(!requiredWithMic.contains(.input))

        // Grant only camera while microphone is denied and screen/input are disabled.
        granted = [.camera]
        denied = [.microphone]
        permissions.refresh()
        #expect(!permissions.baseGranted)
        #expect(permissions.cameraGranted)
        #expect(permissions.isMicrophoneDenied)
        #expect(!permissions.allows(settings), "Selected mic cannot record while mic permission is denied")

        // Switching microphone to None allows silent recording with zero screen/input/mic access.
        settings.setWebcamMicrophone(id: nil, name: nil)
        #expect(RecordingPermissions.required(for: settings, replay: false) == [.camera])
        #expect(permissions.allows(settings), "Silent webcam recording must work with mic denied and screen/input off")
    }

    @Test func formatNegotiationRetainsSupportedOrSelectsClosestFallback() {
        let linkFormats = [
            CameraCaptureFormat(width: 3840, height: 2160, fps: 30),
            CameraCaptureFormat(width: 1920, height: 1080, fps: 60),
            CameraCaptureFormat(width: 1920, height: 1080, fps: 30),
            CameraCaptureFormat(width: 1280, height: 720, fps: 30)
        ]
        let basicFormats = [
            CameraCaptureFormat(width: 1280, height: 720, fps: 30),
            CameraCaptureFormat(width: 640, height: 480, fps: 30)
        ]

        // Exact match is retained without change notice.
        let exact = CameraCaptureFormat.closest(to: CameraCaptureFormat(width: 1920, height: 1080, fps: 60), in: linkFormats)
        #expect(exact.selected == CameraCaptureFormat(width: 1920, height: 1080, fps: 60))
        #expect(!exact.changed)

        // Switching to a camera that lacks 4K30 selects closest supported size (720p30) and flags the change.
        let fallback = CameraCaptureFormat.closest(to: CameraCaptureFormat(width: 3840, height: 2160, fps: 30), in: basicFormats)
        #expect(fallback.selected == CameraCaptureFormat(width: 1280, height: 720, fps: 30))
        #expect(fallback.changed)
    }

    @Test func missingSavedDevicesAreIdentifiedAndCameraSwitchReportsFormatFallback() async {
        let sources = RecordingSources.shared
        let oldCameras = sources.cameras
        let oldMics = sources.microphones
        let setup = RecordingSetup.shared
        let oldPending = setup.pending
        let oldNotice = setup.formatChangeNotice
        let oldOps = setup.webcamSwitchOperations
        setup.webcamSwitchOperations = WebcamSwitchOperations(
            attachedCameraID: { nil },
            detachAdapter: { _ in },
            selectPreviewCamera: { _, _ in },
            stopPreviewCamera: { },
            attachAdapter: { _ in },
            updateCaptureContext: { _, _ in }
        )
        defer {
            sources.cameras = oldCameras
            sources.microphones = oldMics
            setup.pending = oldPending
            setup.formatChangeNotice = oldNotice
            setup.webcamSwitchOperations = oldOps
        }

        let format4K = CameraCaptureFormat(width: 3840, height: 2160, fps: 30)
        let format720 = CameraCaptureFormat(width: 1280, height: 720, fps: 30)
        sources.cameras = [
            RecordingSource(id: "cam-link", name: "Insta360 Link 2 Pro", kind: "camera", deviceTypeLabel: "USB", isVirtualCamera: false, supportedFormats: [format4K, format720]),
            RecordingSource(id: "cam-basic", name: "FaceTime HD Camera", kind: "camera", deviceTypeLabel: "Built-in", isVirtualCamera: false, supportedFormats: [format720])
        ]
        sources.microphones = [
            RecordingSource(id: "mic-desk", name: "Shure MV7", kind: "microphone", deviceTypeLabel: "USB")
        ]

        // Missing saved camera is identified by saved name.
        var settings = RecordingSettings()
        settings.sourceKind = .webcam
        settings.setWebcamCamera(id: "cam-missing", name: "Studio Link 2 Pro")
        settings.setWebcamMicrophone(id: "mic-missing", name: "Rode NT-USB")
        setup.pending = settings
        #expect(setup.missingSavedCameraName == "Studio Link 2 Pro")
        #expect(setup.missingSavedMicrophoneName == "Rode NT-USB")
        #expect(setup.selectionError?.contains("Studio Link 2 Pro") == true)

        // Switching to a connected camera with 4K30, then to a 720p-only camera sets the format notice
        // while keeping the microphone untouched.
        setup.pending.setWebcamCamera(id: "cam-link", name: "Insta360 Link 2 Pro")
        setup.pending.setWebcamMicrophone(id: "mic-desk", name: "Shure MV7")
        setup.pending.webcamFormat = format4K
        #expect(setup.selectionError == nil)

        setup.selectWebcamCamera(id: "cam-basic")
        await setup.waitForWebcamSwitchForTesting()
        #expect(setup.pending.effectiveWebcamCameraID == "cam-basic")
        #expect(setup.pending.effectiveWebcamMicrophoneID == "mic-desk", "Camera switch must preserve microphone selection")
        #expect(setup.pending.webcamFormat == format720)
        #expect(setup.formatChangeNotice?.contains("3840 × 2160") == true)
        #expect(setup.formatChangeNotice?.contains("1280 × 720") == true)

        // Switching back to a camera that supports 720p keeps 720p with no change notice.
        setup.selectWebcamCamera(id: "cam-link")
        await setup.waitForWebcamSwitchForTesting()
        #expect(setup.pending.webcamFormat == format720)
        #expect(setup.formatChangeNotice == nil)
    }

    @Test func usbIdentityParsingAndRegistryClassification() {
        let parsedHex = USBDeviceIdentity.parse(
            uniqueID: "0x142000002e1a4c04",
            modelID: "UVC Camera VendorID_11802 ProductID_19460"
        )
        #expect(parsedHex.locationID == 0x1420_0000)
        #expect(parsedHex.vendorID == 0x2E1A)
        #expect(parsedHex.productID == 0x4C04)

        let parsedModelOnly = USBDeviceIdentity.parse(
            uniqueID: "non-hex-id",
            modelID: "UVC Camera VendorID_11802 ProductID_19461"
        )
        #expect(parsedModelOnly.locationID == nil)
        #expect(parsedModelOnly.vendorID == 0x2E1A)
        #expect(parsedModelOnly.productID == 0x4C05)

        let physicalLink = RecordingSource(id: "0x142000002e1a4c04", name: "Insta360 Link 2 Pro", kind: "camera", deviceTypeLabel: "USB", isVirtualCamera: false)
        let virtualLink = RecordingSource(id: "virtual-insta360", name: "Insta360 Virtual Camera", kind: "camera", deviceTypeLabel: "Virtual", isVirtualCamera: true)
        let basicWebcam = RecordingSource(id: "facetime-builtin", name: "FaceTime HD Camera", kind: "camera", deviceTypeLabel: "Built-in", isVirtualCamera: false)

        #expect(CameraHardwareModel.classify(name: physicalLink.name, modelID: physicalLink.modelID, productID: nil) == .insta360Link2Pro)
        let link2C = RecordingSource(id: "0x142000002e1a4c05", name: "Insta360 Link 2C Pro", kind: "camera", deviceTypeLabel: "USB", isVirtualCamera: false)
        #expect(CameraHardwareModel.classify(name: link2C.name, modelID: link2C.modelID, productID: nil) == .insta360Link2CPro)

        if case .adapter(let adapter) = CameraAdapterRegistry.resolution(for: physicalLink) {
            #expect(adapter.deviceID == physicalLink.id)
        } else {
            Issue.record("Expected physical Insta360 camera to resolve to an adapter")
        }

        if case .virtualHint(let hint) = CameraAdapterRegistry.resolution(for: virtualLink) {
            #expect(hint.contains("physical"))
        } else {
            Issue.record("Expected Insta360 virtual feed to resolve to a physical-camera hint")
        }

        if case .none = CameraAdapterRegistry.resolution(for: basicWebcam) {
            // Expected: basic webcam collapses empty control panel.
        } else {
            Issue.record("Expected basic webcam to resolve to .none")
        }
    }

    @Test func productionTrialGateHidesUnverifiedControlsAndSeparatesLinkModels() async throws {
        let link2Pro = RecordingSource(
            id: "0x142000002e1a4c04",
            name: "Insta360 Link 2 Pro",
            kind: "camera",
            deviceTypeLabel: "USB",
            isVirtualCamera: false
        )
        let link2CPro = RecordingSource(
            id: "0x142000002e1a4c05",
            name: "Insta360 Link 2C Pro",
            kind: "camera",
            deviceTypeLabel: "USB",
            isVirtualCamera: false
        )

        // An `.unverified` gate hides all controls even when UVC probes succeed,
        // while keeping webcam recording unaffected.
        let unverifiedAdapter = Insta360Link2ProAdapter(
            source: link2Pro,
            transport: MockUVCTransport(),
            trialGate: .unverified,
            linkControllerDetector: { false }
        )
        let unverifiedCaps = try await unverifiedAdapter.attach()
        #expect(!unverifiedCaps.supportsPanTilt)
        #expect(!unverifiedCaps.supportsVerifiedStop)
        #expect(!unverifiedCaps.supportsCenter)
        #expect(!unverifiedCaps.supportsZoom)
        #expect(!unverifiedCaps.supportsBuiltInTrackingToggle)
        #expect(!unverifiedCaps.hasAnyControl)
        #expect(unverifiedCaps.availableTrackingModes == [.off])
        #expect(unverifiedCaps.deliveryGaps.contains { $0.contains("signed-build hardware") })

        // Default `.production` gate enables verified controls for Link 2 Pro
        // while keeping built-in tracking toggle and Link 2C Pro gated separately.
        let link2ProVerifiedAdapter = Insta360Link2ProAdapter(
            source: link2Pro,
            transport: MockUVCTransport(),
            trialGate: .production,
            linkControllerDetector: { false }
        )
        let link2ProVerifiedCaps = try await link2ProVerifiedAdapter.attach()
        #expect(link2ProVerifiedCaps.supportsPanTilt)
        #expect(link2ProVerifiedCaps.supportsVerifiedStop)
        #expect(link2ProVerifiedCaps.supportsCenter)
        #expect(link2ProVerifiedCaps.supportsZoom)
        #expect(!link2ProVerifiedCaps.supportsBuiltInTrackingToggle)
        #expect(link2ProVerifiedCaps.availableTrackingModes == [.off, .onDevicePersonFollow])

        // Passing Link 2 Pro trials must NOT unlock Link 2C Pro controls.
        let link2CAdapter = Insta360Link2ProAdapter(
            source: link2CPro,
            transport: MockUVCTransport(),
            trialGate: .production,
            linkControllerDetector: { false }
        )
        let link2CCaps = try await link2CAdapter.attach()
        #expect(!link2CCaps.hasAnyControl, "Link 2C Pro must be verified separately from Link 2 Pro")
        #expect(link2CCaps.availableTrackingModes == [.off])

        // macOS UVC uniqueIDs omit leading zeros on locationID (e.g. 14 hex digits for 0x00100000).
        let shortHexIdentity = USBDeviceIdentity.parse(
            uniqueID: "0x1000002e1a4c06",
            modelID: "UVC Camera VendorID_11802 ProductID_19462"
        )
        #expect(shortHexIdentity.locationID == 0x0010_0000)
        #expect(shortHexIdentity.vendorID == 0x2E1A)
        #expect(shortHexIdentity.productID == 0x4C06)

        // Verified pan/tilt WITHOUT verified stop gates pan/tilt AND blocks On-Device Person Follow,
        // while independently verified Center remains available.
        let panWithoutStopGate = CameraHardwareTrialGate(resultsByModel: [
            .insta360Link2Pro: CameraHardwareTrialResult(
                panTiltVerified: true,
                stopVerified: false,
                centerVerified: true,
                zoomVerified: false,
                builtInTrackingToggleVerified: false
            )
        ])
        let partialAdapter = Insta360Link2ProAdapter(
            source: link2Pro,
            transport: MockUVCTransport(),
            trialGate: panWithoutStopGate,
            linkControllerDetector: { false }
        )
        let partialCaps = try await partialAdapter.attach()
        #expect(!partialCaps.supportsPanTilt, "Pan/tilt stays gated until stopping is also verified")
        #expect(!partialCaps.supportsVerifiedStop)
        #expect(partialCaps.supportsCenter, "Independently verified Center control is exposed")
        #expect(partialCaps.availableTrackingModes == [.off], "Local steering requires verified stopping")
    }

    @Test func insta360AdapterProbesUVCControlsStopsHeldMoveAndLogsTrial() async throws {
        let source = RecordingSource(
            id: "0x142000002e1a4c04",
            name: "Insta360 Link 2 Pro",
            kind: "camera",
            deviceTypeLabel: "USB",
            isVirtualCamera: false
        )
        let verifiedGate = CameraHardwareTrialGate(resultsByModel: [
            .insta360Link2Pro: CameraHardwareTrialResult(
                panTiltVerified: true,
                stopVerified: true,
                centerVerified: true,
                zoomVerified: true,
                builtInTrackingToggleVerified: false
            )
        ])
        let transport = MockUVCTransport()
        let adapter = Insta360Link2ProAdapter(
            source: source,
            transport: transport,
            trialGate: verifiedGate,
            linkControllerDetector: { false }
        )
        await adapter.updateCaptureContext(format: "1920 × 1080 · 30 fps", recordingActive: true)

        let caps = try await adapter.attach()
        #expect(caps.supportsPanTilt)
        #expect(caps.supportsRelativePanTilt)
        #expect(caps.supportsAbsolutePanTilt)
        #expect(caps.supportsVerifiedStop)
        #expect(caps.supportsCenter)
        #expect(caps.supportsZoom)
        #expect(!caps.supportsBuiltInTrackingToggle, "Built-in tracking toggle must remain gated until verified")
        #expect(caps.panRange?.min == -145.0 && caps.panRange?.max == 145.0)
        #expect(caps.zoomRange?.min == 1.0 && caps.zoomRange?.max == 4.0)

        // Start held movement right, then stop on release.
        try await adapter.startMove(direction: .right, speed: 0.5)
        try await adapter.stopMovement()
        let relWrites = transport.writeLog.filter { $0.selector == UVCControlConstants.ctPanTiltRelativeControl }
        #expect(relWrites.count == 2)
        #expect(relWrites[0].payload[0] == 1, "Right move sets positive pan direction byte")
        #expect(relWrites[1].payload == [0, 0, 0, 0], "Stop movement sends zero-speed stop payload")

        // Zoom clamps within device bounds and Center returns to default pan/tilt.
        try await adapter.setZoom(10.0)
        #expect(transport.zoomCur == 400)
        transport.panCur = 72_000; transport.tiltCur = -36_000
        try await adapter.center()
        #expect(transport.panCur == 0 && transport.tiltCur == 0)

        // Trial diagnostics log active format, recording state, and leave stoppedReliably nil until physically observed.
        let log = await adapter.trialLog()
        #expect(!log.isEmpty)
        #expect(log.allSatisfy { $0.firmwareVersion == "1.02" && $0.usbLocationID == "0x14200000" })
        #expect(log.allSatisfy { $0.format == "1920 × 1080 · 30 fps" && $0.recordingActive == true })
        let stopEntry = try #require(log.last { $0.feature == "move.stop" })
        #expect(stopEntry.stoppedReliably == nil, "USB write success must not claim physical stoppedReliably == true")

        await adapter.detach()
        #expect(transport.closeCount == 1)

        // Dual identical cameras without a unique locationID fail safely with ambiguity error.
        let ambiguousTransport = MockUVCTransport()
        ambiguousTransport.openError = CameraControlError.ambiguousUSBDevice("Two identical Link 2 Pro cameras found")
        let ambiguousAdapter = Insta360Link2ProAdapter(
            source: source,
            transport: ambiguousTransport,
            trialGate: verifiedGate,
            linkControllerDetector: { false }
        )
        await #expect(throws: CameraControlError.self) {
            _ = try await ambiguousAdapter.attach()
        }
    }

    @Test func relativePulseNudgeSkipsTrailingStopWhenSuperseded() async throws {
        let source = RecordingSource(
            id: "0x142000002e1a4c04",
            name: "Insta360 Link 2 Pro",
            kind: "camera",
            deviceTypeLabel: "USB",
            isVirtualCamera: false
        )
        let verifiedGate = CameraHardwareTrialGate(resultsByModel: [
            .insta360Link2Pro: CameraHardwareTrialResult(
                panTiltVerified: true,
                stopVerified: true,
                centerVerified: false,
                zoomVerified: false,
                builtInTrackingToggleVerified: false
            )
        ])
        let transport = MockUVCTransport()
        transport.supportsAbsolutePanTilt = false
        transport.supportsRelativePanTilt = true
        let adapter = Insta360Link2ProAdapter(
            source: source,
            transport: transport,
            trialGate: verifiedGate,
            linkControllerDetector: { false }
        )
        _ = try await adapter.attach()

        // Start a relative-pulse nudge (which sleeps ~80ms) and immediately supersede it.
        let nudgeTask = Task {
            try? await adapter.nudge(panDelta: 0.4, tiltDelta: 0)
        }
        try await Task.sleep(for: .milliseconds(15))
        await adapter.cancelPendingCommands()
        await nudgeTask.value

        let relWrites = transport.writeLog.filter { $0.selector == UVCControlConstants.ctPanTiltRelativeControl }
        #expect(relWrites.count == 1, "Superseded pulse nudge must not emit a late trailing stop")
        #expect(relWrites.first?.payload != [0, 0, 0, 0])
    }

    @Test func absoluteOnlyGimbalQuantizesStepsAndRepeatsWhileHeld() async throws {
        let source = RecordingSource(
            id: "0x1000002e1a4c06",
            name: "Insta360 Link 2 Pro",
            kind: "camera",
            deviceTypeLabel: "USB",
            isVirtualCamera: false,
            modelID: "UVC Camera VendorID_11802 ProductID_19462"
        )
        let verifiedGate = CameraHardwareTrialGate(resultsByModel: [
            .insta360Link2Pro: CameraHardwareTrialResult(
                panTiltVerified: true,
                stopVerified: true,
                centerVerified: false,
                zoomVerified: false,
                builtInTrackingToggleVerified: false
            )
        ])
        let transport = MockUVCTransport()
        transport.supportsRelativePanTilt = false
        transport.supportsAbsolutePanTilt = true
        let adapter = Insta360Link2ProAdapter(
            source: source,
            transport: transport,
            trialGate: verifiedGate,
            linkControllerDetector: { false }
        )
        let caps = try await adapter.attach()
        #expect(caps.supportsPanTilt)
        #expect(!caps.supportsRelativePanTilt)
        #expect(caps.supportsAbsolutePanTilt)

        // Initial tilt-up press nudges gently by 1 resolution step (3600 arcsec = 1°).
        try await adapter.startMove(direction: .up, speed: 0.6)
        try await adapter.stopMovement()
        #expect(transport.tiltCur >= 3_600)
        #expect(transport.tiltCur % 3_600 == 0)

        // Holding a direction streams smooth small resolution-aligned steps (~33 Hz) until released.
        let controller = CameraMovementController(adapterResolver: { _ in .adapter(adapter) })
        await controller.selectCamera(source)
        let writesBefore = transport.writeLog.filter { $0.selector == UVCControlConstants.ctPanTiltAbsoluteControl }.count
        let panBefore = transport.panCur
        controller.startHoldMove(.right, speed: 0.6)
        try await Task.sleep(for: .milliseconds(360))
        controller.stopHoldMove()
        await controller.flushCommandsForTesting()
        let panAfterStop = transport.panCur
        let absWrites = transport.writeLog.filter { $0.selector == UVCControlConstants.ctPanTiltAbsoluteControl }.dropFirst(writesBefore)
        #expect(absWrites.count >= 5, "Smooth gimbal glide should emit multiple small increments, not a few large jumps")
        #expect(panAfterStop > panBefore + 18_000)
        #expect(panAfterStop % 3_600 == 0)

        // No trailing steps after release.
        try await Task.sleep(for: .milliseconds(100))
        #expect(transport.panCur == panAfterStop, "Smooth timer must stop immediately on release")
    }

    @Test func smoothTrackingVelocityGlidesAndDeceleratesOnAbsoluteGimbal() async throws {
        let source = RecordingSource(
            id: "0x1000002e1a4c06",
            name: "Insta360 Link 2 Pro",
            kind: "camera",
            deviceTypeLabel: "USB",
            isVirtualCamera: false,
            modelID: "UVC Camera VendorID_11802 ProductID_19462"
        )
        let transport = MockUVCTransport()
        transport.supportsRelativePanTilt = false
        transport.supportsAbsolutePanTilt = true
        let adapter = Insta360Link2ProAdapter(
            source: source,
            transport: transport,
            trialGate: .production,
            linkControllerDetector: { false }
        )
        _ = try await adapter.attach()

        let panStart = transport.panCur
        let writesBefore = transport.writeLog.filter { $0.selector == UVCControlConstants.ctPanTiltAbsoluteControl }.count
        try await adapter.setTrackingVelocity(pan: 0.25, tilt: 0.10)
        try await Task.sleep(for: .milliseconds(500))
        try await adapter.setTrackingVelocity(pan: 0, tilt: 0)
        // Jerk-limited S-curve ease-out takes longer than a hard stop.
        try await Task.sleep(for: .milliseconds(1_000))

        let absWrites = transport.writeLog.filter { $0.selector == UVCControlConstants.ctPanTiltAbsoluteControl }.dropFirst(writesBefore)
        #expect(absWrites.count >= 4, "Continuous tracking velocity should emit multiple smooth 1°-quantized writes")
        #expect(transport.panCur > panStart + 10_800)
        #expect(transport.tiltCur > 0)
        #expect(transport.panCur % 3_600 == 0)

        let settledPan = transport.panCur
        try await Task.sleep(for: .milliseconds(150))
        #expect(transport.panCur == settledPan, "Tracking velocity should settle smoothly to zero")
    }

    @Test func cinematicAxisMotionEasesInAndOutWithoutJerkSpikesOrBounce() {
        var motion = CinematicAxisMotion(accelerationResponse: 5.5, decelerationResponse: 8.0, maxAcceleration: 70)
        let dt = 1.0 / 60.0
        var velocities: [Double] = [0]
        for _ in 0..<60 { velocities.append(motion.step(toward: 30, dt: dt, restThreshold: 0.4)) }

        // Ease-in: the first tick barely moves (no velocity step), then speed rises monotonically
        // without overshooting the commanded speed.
        #expect(velocities[1] < 1.0)
        #expect(zip(velocities, velocities.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 })
        #expect(velocities.last! > 15 && velocities.last! <= 30.0001)

        // Acceleration never exceeds the cap.
        let accels = zip(velocities, velocities.dropFirst()).map { ($1 - $0) / dt }
        #expect(accels.allSatisfy { abs($0) <= 70.0001 })

        // Ease-out: acceleration is continuous, so speed may creep for a tick before
        // rolling off; afterwards it decelerates monotonically to rest without reversing.
        let cruise = motion.velocity
        var settling: [Double] = [cruise]
        for _ in 0..<120 { settling.append(motion.step(toward: 0, dt: dt, restThreshold: 0.4)) }
        #expect(settling.allSatisfy { $0 >= 0 })
        #expect(settling.max()! <= cruise + 0.5)
        let rolloff = settling.dropFirst(5)
        #expect(zip(rolloff, rolloff.dropFirst()).allSatisfy { $1 <= $0 + 1e-9 })
        #expect(motion.isAtRest)
    }

    @Test func oneEuroFilterSuppressesJitterButFollowsRealMotion() {
        var filter = OneEuroFilter(minCutoff: 0.9, beta: 3.0)
        // Standing subject with ±0.01 detector jitter at ~16 Hz.
        var maxDeviation = 0.0
        for i in 0..<40 {
            let noisy = 0.5 + (i.isMultiple(of: 2) ? 0.01 : -0.01)
            let out = filter.filter(noisy, at: Double(i) * 0.06)
            if i > 5 { maxDeviation = max(maxDeviation, abs(out - 0.5)) }
        }
        #expect(maxDeviation < 0.005, "Jitter should be heavily attenuated while the subject is still")

        // Subject walks steadily across frame: filter keeps up with low lag.
        var moving = OneEuroFilter(minCutoff: 0.9, beta: 3.0)
        var last = 0.0
        for i in 0..<30 {
            let t = Double(i) * 0.06
            last = moving.filter(0.2 + 0.4 * t, at: t)
        }
        let truth = 0.2 + 0.4 * (29 * 0.06)
        #expect(abs(truth - last) < 0.05, "Filter must not lag far behind a moving subject")
    }

    @Test func personFollowHysteresisGlidesBackToTargetInsteadOfChattering() {
        var tracker = PersonFollowTracker()
        tracker.minCommandInterval = 0
        tracker.deadZoneWidth = 0.16 // half = 0.08
        tracker.settleZoneFraction = 0.30 // release at 0.024
        func box(midX: Double) -> CGRect { CGRect(x: midX - 0.08, y: 0.30, width: 0.16, height: 0.40) }

        #expect(tracker.update(candidates: [box(midX: 0.50)], at: 0).status == .centered)
        // Inside the dead zone: no motion.
        #expect(tracker.update(candidates: [box(midX: 0.56)], at: 0.1).status == .centered)
        // Leaves the dead zone: engages.
        let engaged = tracker.update(candidates: [box(midX: 0.60)], at: 0.2)
        #expect(engaged.status == .following && engaged.panDelta > 0)
        // Back inside the dead zone but not yet near target: keeps gliding (hysteresis), slower.
        let gliding = tracker.update(candidates: [box(midX: 0.55)], at: 0.3)
        #expect(gliding.status == .following)
        #expect(gliding.panDelta > 0 && gliding.panDelta < engaged.panDelta)
        // Reaches the settle zone: releases and eases out.
        let settled = tracker.update(candidates: [box(midX: 0.52)], at: 0.4)
        #expect(settled.status == .centered && settled.shouldStopMovement)
        // Tiny drift inside the dead zone after settling does not re-trigger.
        #expect(tracker.update(candidates: [box(midX: 0.56)], at: 0.5).status == .centered)

        // Steering saturates softly below the axis limit.
        let far = tracker.update(candidates: [box(midX: 0.78)], at: 0.6)
        #expect(far.panDelta > 0 && far.panDelta < tracker.maxPanStep)
    }

    @Test func dragToTrackAndMicroAdjustFramingWorkAcrossMirroringAndReset() async {
        // 1. Aspect-fit and mirror coordinate conversion for drag-to-track overlay.
        let videoRect = WebcamTrackingOverlay.aspectFitRect(in: CGSize(width: 640, height: 480), aspectRatio: 16.0 / 9.0)
        #expect(abs(videoRect.width - 640) < 0.5)
        #expect(abs(videoRect.height - 360) < 0.5)
        #expect(abs(videoRect.minY - 60) < 0.5)

        // Tiny accidental tap/drag is ignored.
        let tiny = WebcamTrackingOverlay.normalizedUnmirroredRect(
            from: CGRect(x: 100, y: 100, width: 8, height: 8),
            in: videoRect,
            mirrored: false
        )
        #expect(tiny == nil)

        // Dragging on the right side of a mirrored preview maps to the left side of the physical camera frame.
        let mirroredDrag = WebcamTrackingOverlay.normalizedUnmirroredRect(
            from: CGRect(x: 480, y: 150, width: 128, height: 180),
            in: videoRect,
            mirrored: true
        )
        #expect(mirroredDrag != nil)
        #expect(abs((mirroredDrag?.minX ?? -1) - 0.05) < 0.01)
        #expect(abs((mirroredDrag?.minY ?? -1) - 0.25) < 0.01)

        // 2. Drag-to-track immediately activates tracking on the selected subject and steers toward it.
        var caps = CameraControlCapabilities()
        caps.supportsPanTilt = true
        caps.supportsAbsolutePanTilt = true
        caps.supportsVerifiedStop = true
        caps.supportsCenter = true
        let adapter = StubCameraAdapter(deviceID: "cam-drag", deviceName: "Insta360 Link 2 Pro", capabilities: caps, builtInTrackingState: .unchecked)
        let source = RecordingSource(id: "cam-drag", name: "Insta360 Link 2 Pro", kind: "camera")
        let controller = CameraMovementController(adapterResolver: { _ in .adapter(adapter) })
        await controller.selectCamera(source)

        let draggedRect = CGRect(x: 0.70, y: 0.30, width: 0.16, height: 0.36)
        await controller.selectTrackingTarget(normalizedRect: draggedRect)
        #expect(controller.trackingMode == .onDevicePersonFollow)
        #expect(controller.previewSubjectBox == draggedRect)
        #expect(!controller.needsBuiltInTrackingConfirmation)

        // Micro-adjust while tracking pauses Vision steering while held and preserves tracking + new framing on release.
        let nudgesBeforeMicro = adapter.nudges.count
        await controller.beginManualMove(.up)
        controller.injectDetectionsForTesting([CGRect(x: 0.72, y: 0.32, width: 0.16, height: 0.36)], at: 5.0)
        await controller.flushCommandsForTesting()
        #expect(adapter.nudges.count == nudgesBeforeMicro, "Vision must not fight manual micro-adjustment while arrow is held")

        await controller.endManualMove()
        #expect(controller.trackingMode == .onDevicePersonFollow)
        let afterUpBox = CGRect(x: 0.42, y: 0.46, width: 0.16, height: 0.36) // mid = (0.50, 0.64)
        controller.injectDetectionsForTesting([afterUpBox], at: 5.1)
        await controller.flushCommandsForTesting()
        #expect(controller.hasCustomFramingTarget)
        #expect(abs(controller.framingTarget.y - 0.64) < 0.01)
        #expect(controller.previewFramingTarget(mirrored: false) != nil)

        // Reset framing restores center target without turning tracking off.
        controller.resetFramingOffset()
        #expect(!controller.hasCustomFramingTarget)
        #expect(controller.trackingMode == .onDevicePersonFollow)
    }

    @Test func captureOrientationMappingCoversAllRotationsAndMirroring() {
        #expect(SharedWebcamCameraCapture.imageOrientation(rotationAngle: 0, isMirrored: false) == .up)
        #expect(SharedWebcamCameraCapture.imageOrientation(rotationAngle: 0, isMirrored: true) == .upMirrored)
        #expect(SharedWebcamCameraCapture.imageOrientation(rotationAngle: 90, isMirrored: false) == .right)
        #expect(SharedWebcamCameraCapture.imageOrientation(rotationAngle: 90, isMirrored: true) == .rightMirrored)
        #expect(SharedWebcamCameraCapture.imageOrientation(rotationAngle: 180, isMirrored: false) == .down)
        #expect(SharedWebcamCameraCapture.imageOrientation(rotationAngle: 180, isMirrored: true) == .downMirrored)
        #expect(SharedWebcamCameraCapture.imageOrientation(rotationAngle: 270, isMirrored: false) == .left)
        #expect(SharedWebcamCameraCapture.imageOrientation(rotationAngle: 270, isMirrored: true) == .leftMirrored)
    }

    @Test func personFollowTrackerCoversAcquisitionDeadzoneLossAmbiguityStaleAndMirroring() {
        var tracker = PersonFollowTracker()

        // 1. Starts with person nearest the center (not the person at the edge).
        let edgePerson = CGRect(x: 0.02, y: 0.30, width: 0.16, height: 0.40)
        let centerPerson = CGRect(x: 0.42, y: 0.30, width: 0.16, height: 0.40) // mid = (0.50, 0.50)
        let initial = tracker.update(candidates: [edgePerson, centerPerson], at: 1.0)
        #expect(initial.status == .centered)
        #expect(initial.subjectBox == centerPerson)
        #expect(initial.panDelta == 0 && initial.tiltDelta == 0)
        #expect(initial.shouldStopMovement)

        // 2. Subject moves right and slightly up (outside deadzone): emits small bounded nudge.
        let movedRight = CGRect(x: 0.62, y: 0.15, width: 0.16, height: 0.36) // mid = (0.70, 0.33)
        let steer = tracker.update(candidates: [edgePerson, movedRight], at: 1.25)
        #expect(steer.status == .following)
        #expect(steer.subjectBox == movedRight)
        #expect(steer.panDelta > 0 && steer.panDelta <= tracker.maxPanStep)
        #expect(steer.tiltDelta > 0 && steer.tiltDelta <= tracker.maxTiltStep)
        // Preview mirroring flips preview outline horizontally without flipping physical panDelta.
        let mirroredBox = steer.previewOutline(mirrored: true)
        #expect(mirroredBox != nil)
        #expect(abs((mirroredBox?.minX ?? 0) - (1.0 - movedRight.maxX)) < 0.001)

        // 3. Rate limiting suppresses back-to-back commands inside minCommandInterval.
        let throttled = tracker.update(candidates: [movedRight], at: 1.30)
        #expect(throttled.status == .following)
        #expect(throttled.panDelta == 0 && throttled.tiltDelta == 0)

        // 4. Crossing / second person right next to tracked subject stops steering as ambiguous.
        let crossingA = CGRect(x: 0.61, y: 0.15, width: 0.16, height: 0.36)
        let crossingB = CGRect(x: 0.63, y: 0.16, width: 0.16, height: 0.36)
        let ambiguous = tracker.update(candidates: [crossingA, crossingB], at: 1.60)
        #expect(ambiguous.status == .ambiguous)
        #expect(ambiguous.shouldStopMovement)
        #expect(ambiguous.panDelta == 0 && ambiguous.tiltDelta == 0)

        // 5. Subject disappears -> targetLost and stop movement.
        let lost = tracker.update(candidates: [], at: 1.90)
        #expect(lost.status == .targetLost)
        #expect(lost.shouldStopMovement)
        #expect(lost.subjectBox == nil)

        // 6. Stale detections trigger stop after staleTimeout.
        let stale = tracker.evaluateStaleness(at: 3.0)
        #expect(stale?.status == .stale)
        #expect(stale?.shouldStopMovement == true)
    }

    @Test func visionDetectorDropsStaleFramesAndIgnoresOldGeneration() async throws {
        let detector = WebcamPersonFollowDetector(minAnalysisInterval: 0.01) { _, _ in
            Thread.sleep(forTimeInterval: 0.04)
            return [CGRect(x: 0.4, y: 0.3, width: 0.2, height: 0.4)]
        }
        let receivedLock = NSLock()
        var receivedGenerations: [UInt64] = []
        detector.onDetections = { _, _, gen in
            receivedLock.withLock { receivedGenerations.append(gen) }
        }
        detector.setGeneration(1)

        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pb)
        #expect(status == kCVReturnSuccess)
        let pixelBuffer = try #require(pb)

        // Rapidly enqueue 10 frames while worker is busy — stale frames must be discarded.
        for i in 0..<10 {
            detector.enqueue(pixelBuffer: pixelBuffer, orientation: .up, timestamp: Double(i) * 0.005, generation: 1)
        }
        #expect(detector.droppedAnalysisFrames > 0, "Detector must discard stale queued frames instead of backing up")

        // Bump generation immediately; late results from generation 1 must not be emitted.
        detector.setGeneration(2)
        try await Task.sleep(for: .milliseconds(120))
        let gens = receivedLock.withLock { receivedGenerations }
        #expect(!gens.contains(1), "Invalidated generation results must be dropped")
    }

    @Test func movementControllerArbitratesSingleControllerStopsAndHandlesInlineErrors() async {
        var caps = CameraControlCapabilities()
        caps.supportsPanTilt = true
        caps.supportsRelativePanTilt = true
        caps.supportsAbsolutePanTilt = true
        caps.supportsVerifiedStop = true
        caps.supportsCenter = true
        caps.supportsZoom = true
        caps.zoomRange = CameraControlRange(min: 1.0, max: 4.0, step: 0.1, unit: "×")

        let adapterA = StubCameraAdapter(deviceID: "cam-a", deviceName: "Link 2 Pro A", capabilities: caps, builtInTrackingState: .unchecked)
        let adapterB = StubCameraAdapter(deviceID: "cam-b", deviceName: "Link 2 Pro B", capabilities: caps, builtInTrackingState: .inactive)
        let sourceA = RecordingSource(id: "cam-a", name: "Link 2 Pro A", kind: "camera")
        let sourceB = RecordingSource(id: "cam-b", name: "Link 2 Pro B", kind: "camera")
        let sourceVirtual = RecordingSource(id: "cam-virt", name: "Insta360 Virtual Camera", kind: "camera", isVirtualCamera: true)
        let sourceBasic = RecordingSource(id: "cam-basic", name: "Basic Cam", kind: "camera")

        let controller = CameraMovementController(adapterResolver: { source in
            switch source.id {
            case "cam-a": return .adapter(adapterA)
            case "cam-b": return .adapter(adapterB)
            case "cam-virt": return .virtualHint("Select the physical Link 2 Pro to control movement.")
            default: return .none
            }
        })

        // Basic webcam collapses empty panel.
        await controller.selectCamera(sourceBasic)
        #expect(!controller.shouldShowPanel)
        #expect(controller.trackingMode == .off)

        // Virtual camera shows hint instead of controls.
        await controller.selectCamera(sourceVirtual)
        #expect(controller.shouldShowPanel)
        #expect(controller.capabilities.controlHint?.contains("physical") == true)
        #expect(controller.availableTrackingModes == [.off])

        // Physical camera starts in Off and prompts before local follow when built-in tracking is unchecked.
        await controller.selectCamera(sourceA)
        #expect(controller.trackingMode == .off)
        #expect(controller.availableTrackingModes == [.off, .onDevicePersonFollow])
        await controller.setTrackingMode(.onDevicePersonFollow)
        #expect(controller.needsBuiltInTrackingConfirmation)
        #expect(controller.trackingMode == .off)

        // Confirming built-in tracking is off enables local follow and steers on off-center detections.
        await controller.confirmBuiltInTrackingDisabledAndEnableFollow()
        #expect(controller.trackingMode == .onDevicePersonFollow)
        controller.injectDetectionsForTesting([CGRect(x: 0.72, y: 0.35, width: 0.16, height: 0.35)], at: 10.0)
        await controller.flushCommandsForTesting()
        #expect(!adapterA.nudges.isEmpty)

        // Directional arrows while tracking is active micro-adjust the gimbal while keeping tracking ON,
        // and release stops the manual move and re-anchors the framing target on the next detection.
        await controller.beginManualMove(.left)
        #expect(controller.trackingMode == .onDevicePersonFollow)
        #expect(controller.heldDirection == .left)
        await controller.endManualMove()
        #expect(controller.heldDirection == nil)
        #expect(controller.trackingMode == .onDevicePersonFollow)
        #expect(adapterA.stopCount >= 1)
        // Re-anchor framing target to the subject's new position after micro-adjust.
        let shiftedBox = CGRect(x: 0.58, y: 0.42, width: 0.16, height: 0.35) // mid = (0.66, 0.595)
        controller.injectDetectionsForTesting([shiftedBox], at: 10.2)
        await controller.flushCommandsForTesting()
        #expect(controller.hasCustomFramingTarget)
        #expect(abs(controller.framingTarget.x - shiftedBox.midX) < 0.01)
        #expect(controller.followStatus == .centered)

        // Inline error from adapter surfaces in controlError without losing attachment or capabilities.
        adapterA.nextError = CameraControlError.transportFailed("USB stall")
        await controller.center()
        #expect(controller.controlError?.contains("USB stall") == true)
        #expect(controller.capabilities.supportsPanTilt)

        // Camera change cancels pending commands and detaches old adapter before enabling the new one.
        await controller.selectCamera(sourceB)
        #expect(adapterA.cancelCount >= 1)
        #expect(adapterA.detachCount == 1)
        #expect(controller.attachedDeviceID == "cam-b")
        #expect(controller.trackingMode == .off)

        // On adapterB (builtInTrackingState == .inactive), local follow activates directly;
        // Center ends automatic follow immediately.
        await controller.setTrackingMode(.onDevicePersonFollow)
        #expect(controller.trackingMode == .onDevicePersonFollow)
        await controller.center()
        #expect(controller.trackingMode == .off)
        #expect(controller.previewOutline(mirrored: false) == nil)
    }

    @Test func visionFrameAgeRejectionStopCancelOrderFocusLossAndFastDpadTap() async {
        var caps = CameraControlCapabilities()
        caps.supportsPanTilt = true
        caps.supportsRelativePanTilt = true
        caps.supportsVerifiedStop = true
        let adapter = StubCameraAdapter(deviceID: "cam-safe", deviceName: "Link 2 Pro", capabilities: caps, builtInTrackingState: .inactive)
        let source = RecordingSource(id: "cam-safe", name: "Link 2 Pro", kind: "camera")

        var mockNow = 10.0
        let controller = CameraMovementController(
            adapterResolver: { _ in .adapter(adapter) },
            nowProvider: { mockNow }
        )
        await controller.selectCamera(source)
        await controller.setTrackingMode(.onDevicePersonFollow)
        #expect(controller.trackingMode == .onDevicePersonFollow)

        // 1. Expired detection (age > staleTimeout) must be rejected without nudging the adapter.
        mockNow = 12.0
        controller.injectDetectionsForTesting([CGRect(x: 0.78, y: 0.35, width: 0.16, height: 0.35)], at: 10.0)
        await controller.flushCommandsForTesting()
        #expect(adapter.nudges.isEmpty, "Expired Vision detection must never steer the camera")

        // 2. Fresh detection steers; target loss cancels pending commands BEFORE stopMovement.
        mockNow = 12.1
        controller.injectDetectionsForTesting([CGRect(x: 0.78, y: 0.35, width: 0.16, height: 0.35)], at: 12.05)
        await controller.flushCommandsForTesting()
        #expect(adapter.nudges.count == 1)

        let eventsBeforeLoss = adapter.events.count
        mockNow = 12.4
        controller.injectDetectionsForTesting([], at: 12.35)
        await controller.flushCommandsForTesting()
        let lossEvents = Array(adapter.events.dropFirst(eventsBeforeLoss))
        #expect(lossEvents == ["cancel", "stop"], "Stop decision must cancel pending adapter commands before stopMovement")

        // 3. Focus loss must transition trackingMode back to .off so follow is never wedged.
        await controller.stopAllMovement(reason: .focusLost)
        #expect(controller.trackingMode == .off)
        #expect(controller.followStatus == .idle)
        await controller.setTrackingMode(.onDevicePersonFollow)
        #expect(controller.trackingMode == .onDevicePersonFollow, "Follow must cleanly re-enable after focus loss")

        // 4. Synchronous fast D-pad tap (press immediately followed by release) never starts runaway movement.
        let eventsBeforeTap = adapter.events.count
        controller.startHoldMove(.right)
        controller.stopHoldMove()
        #expect(controller.heldDirection == nil)
        await controller.flushCommandsForTesting()
        let tapEvents = Array(adapter.events.dropFirst(eventsBeforeTap))
        #expect(!tapEvents.contains("startMove:Right"), "Cancelled fast tap must not send startMove after release")
        #expect(tapEvents.last == "stop", "Fast tap release must always send stop")
    }

    @Test func serializedCameraSwitchesDetachOldAdapterFirstAndGateReadinessByCameraAndFormat() async {
        let sources = RecordingSources.shared
        let setup = RecordingSetup.shared
        let preview = WebcamPreviewController.shared

        let oldCameras = sources.cameras
        let oldMics = sources.microphones
        let oldPending = setup.pending
        let oldOps = setup.webcamSwitchOperations
        let oldPresented = setup.isPresented
        defer {
            sources.cameras = oldCameras
            sources.microphones = oldMics
            setup.pending = oldPending
            setup.webcamSwitchOperations = oldOps
            setup.setPresentedForTesting(oldPresented)
            preview.setPreviewStateForTesting(cameraID: nil, requestedFormat: nil, actualFormat: nil, ready: false)
        }

        let fmt1080 = CameraCaptureFormat(width: 1920, height: 1080, fps: 30)
        let fmt720 = CameraCaptureFormat(width: 1280, height: 720, fps: 30)
        sources.cameras = [
            RecordingSource(id: "cam-a", name: "Cam A", kind: "camera", supportedFormats: [fmt1080, fmt720]),
            RecordingSource(id: "cam-b", name: "Cam B", kind: "camera", supportedFormats: [fmt1080, fmt720]),
            RecordingSource(id: "cam-c", name: "Cam C", kind: "camera", supportedFormats: [fmt720])
        ]
        sources.microphones = [
            RecordingSource(id: "mic-desk", name: "Desk Mic", kind: "microphone")
        ]

        var log: [String] = []
        var attachedID: String? = "cam-a"
        setup.webcamSwitchOperations = WebcamSwitchOperations(
            attachedCameraID: { attachedID },
            detachAdapter: { _ in
                log.append("detach")
                attachedID = nil
                try? await Task.sleep(for: .milliseconds(15))
            },
            selectPreviewCamera: { id, _ in
                log.append("preview:\(id)")
                try? await Task.sleep(for: .milliseconds(25))
            },
            stopPreviewCamera: {
                log.append("stopPreview")
            },
            attachAdapter: { source in
                attachedID = source?.id
                log.append("attach:\(source?.id ?? "nil")")
            },
            updateCaptureContext: { _, _ in }
        )

        var settings = RecordingSettings()
        settings.sourceKind = .webcam
        settings.setWebcamCamera(id: "cam-a", name: "Cam A")
        settings.setWebcamMicrophone(id: "mic-desk", name: "Desk Mic")
        settings.webcamFormat = fmt1080
        setup.pending = settings

        // Rapid A -> B -> C switches serialize cleanly, detach before preview, and never attach superseded B.
        setup.selectWebcamCamera(id: "cam-a")
        setup.selectWebcamCamera(id: "cam-b")
        setup.selectWebcamCamera(id: "cam-c")
        await setup.waitForWebcamSwitchForTesting()

        #expect(setup.pending.effectiveWebcamCameraID == "cam-c")
        #expect(setup.pending.effectiveWebcamMicrophoneID == "mic-desk")
        #expect(!log.contains("attach:cam-b"), "Superseded camera B must never attach its adapter")
        #expect(log.last == "attach:cam-c")
        if let firstPreview = log.firstIndex(where: { $0.hasPrefix("preview:") }),
           let firstDetach = log.firstIndex(of: "detach") {
            #expect(firstDetach < firstPreview, "Old adapter must detach before preview switches")
        } else {
            Issue.record("Expected detach and preview entries in switch log: \(log)")
        }

        // Rapid A -> B -> A resolves cleanly to final camera A.
        log.removeAll()
        setup.selectWebcamCamera(id: "cam-a")
        setup.selectWebcamCamera(id: "cam-b")
        setup.selectWebcamCamera(id: "cam-a")
        await setup.waitForWebcamSwitchForTesting()
        #expect(log.last == "attach:cam-a")
        #expect(!log.contains("attach:cam-b"))

        // Readiness is strictly keyed to active camera ID and requested format.
        preview.setPreviewStateForTesting(cameraID: "cam-a", requestedFormat: fmt1080, actualFormat: fmt1080, ready: true)
        #expect(preview.isReady(forCameraID: "cam-a", requestedFormat: fmt1080))
        #expect(!preview.isReady(forCameraID: "cam-b", requestedFormat: fmt1080), "Stale camera A readiness must not arm camera B")
        #expect(!preview.isReady(forCameraID: "cam-a", requestedFormat: fmt720), "Stale 1080p readiness must not arm 720p")
    }

    @Test func guardedWebcamRecoveryRequiresFreshSampleSupportsStopCancellationAndCleansFailedStartup() async throws {
        let session = RecordingSession.shared
        let preview = WebcamPreviewController.shared
        defer {
            session.resetWebcamTestState()
            preview.resetSampleCountersForTesting()
        }

        // 1. Fresh sample wait verifies dimensions and ignores mismatched frames.
        preview.resetSampleCountersForTesting()
        let waitTask = Task {
            await preview.waitForFreshCameraSample(expectedDimensions: (1920, 1080), timeout: 0.4)
        }
        try await Task.sleep(for: .milliseconds(30))
        preview.simulateFreshVideoFrameForTesting(width: 1280, height: 720) // wrong dimensions
        try await Task.sleep(for: .milliseconds(30))
        preview.simulateFreshVideoFrameForTesting(width: 1920, height: 1080) // established dimensions
        let matched = await waitTask.value
        #expect(matched)

        // 2. Startup failure during `.preparing` must NOT write a Session.json checkpoint and removes startup dir.
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("webcam-startup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var webcamSettings = RecordingSettings()
        webcamSettings.sourceKind = .webcam
        webcamSettings.setWebcamCamera(id: "cam-1", name: "Link 2 Pro")
        webcamSettings.webcamFormat = CameraCaptureFormat(width: 1920, height: 1080, fps: 30)

        let project = ScreenRecordingProject(name: "Test Webcam")
        session.configureWebcamStateForTesting(
            phase: .preparing,
            settings: webcamSettings,
            directory: tempRoot,
            project: project,
            hasStarted: false
        )
        session.simulateWebcamInputFailureForTesting(deviceID: "cam-1", message: "USB dropped", isCamera: true)
        #expect(!FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent("Session.json").path),
                "Input failure during preparing must not write a recovery checkpoint")
        session.cleanupFailedWebcamStartupForTesting()
        #expect(!FileManager.default.fileExists(atPath: tempRoot.path),
                "Failed startup must delete its temporary recording directory")
        #expect(session.failedInputID == nil && session.failedInputName == nil)

        // 3. Guarded recovery while paused: no fresh sample keeps session paused; concurrent calls run once; fresh sample resumes.
        session.configureWebcamStateForTesting(
            phase: .recording,
            settings: webcamSettings,
            directory: nil,
            project: project,
            hasStarted: true,
            activeFormat: CameraCaptureFormat(width: 1920, height: 1080, fps: 30)
        )
        session.simulateWebcamInputFailureForTesting(deviceID: "cam-1", message: "Disconnected", isCamera: true)
        #expect(session.phase == .paused)
        #expect(session.failedInputID == "cam-1")

        var recoveryAttempts = 0
        session.webcamRecoveryHook = { _, _, _ in
            recoveryAttempts += 1
            try await Task.sleep(for: .milliseconds(40))
            return false // No fresh sample delivered
        }
        // Trigger both resume() and reconnectFailedWebcamInput() concurrently — must share ONE guarded task.
        session.resume()
        await session.reconnectFailedWebcamInput()
        #expect(recoveryAttempts == 1, "Concurrent Resume and Reconnect must share one guarded recovery operation")
        #expect(session.phase == .paused, "Reconnected input without fresh samples must stay paused")
        #expect(session.failedInputID == "cam-1")
        #expect(session.error?.contains("capture data") == true)

        // Stop during an in-flight reconnect cancels recovery cleanly and exits active state.
        session.webcamRecoveryHook = { _, _, _ in
            try await Task.sleep(for: .seconds(5))
            return true
        }
        session.resume()
        try await Task.sleep(for: .milliseconds(25))
        #expect(session.isReconnectingInput)
        await session.stop()
        #expect(!session.isReconnectingInput)
        #expect(!session.isActive)
        #expect(session.phase == .failed)

        // Fresh sample delivered -> clears failure and resumes recording.
        session.configureWebcamStateForTesting(
            phase: .recording,
            settings: webcamSettings,
            directory: nil,
            project: project,
            hasStarted: true
        )
        session.simulateWebcamInputFailureForTesting(deviceID: "cam-1", message: "Disconnected", isCamera: true)
        session.webcamRecoveryHook = { _, _, _ in true }
        await session.reconnectFailedWebcamInput()
        #expect(session.phase == .recording)
        #expect(session.failedInputID == nil)
        #expect(session.error == nil)
    }

    @Test func webcamTakeInsertsFullFrameVideoAndLinkedAudioWhileScreenOverlayIsPreserved() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ScreenRecordingProject.self, RecordingTake.self, SequenceProject.self, configurations: config)
        let context = container.mainContext

        // 1. Webcam take with independent camera + desk mic.
        let webcamProject = ScreenRecordingProject(name: "Webcam Project")
        var webcamSettings = RecordingSettings()
        webcamSettings.sourceKind = .webcam
        webcamSettings.setWebcamCamera(id: "cam-link", name: "Insta360 Link 2 Pro")
        webcamSettings.setWebcamMicrophone(id: "mic-shure", name: "Shure MV7")
        webcamSettings.webcamFormat = CameraCaptureFormat(width: 1920, height: 1080, fps: 30)
        webcamProject.settings = webcamSettings
        context.insert(webcamProject)

        var camPres = RecordingClipPresentation()
        camPres.role = .camera
        camPres.cameraFillsFrame = true
        camPres.sourceAspectRatio = 16.0 / 9.0

        let webcamTake = RecordingTake(name: "Webcam Take 1")
        webcamTake.project = webcamProject
        webcamTake.duration = 8.5
        webcamTake.components = [
            RecordingComponent(
                role: .camera,
                name: "Insta360 Link 2 Pro",
                filePath: "Media/ScreenRecordings/webcam/Camera.mov",
                duration: 8.5,
                width: 1920,
                height: 1080,
                fps: 30,
                captureFormat: CameraCaptureFormat(width: 1920, height: 1080, fps: 30),
                sourceID: "cam-link",
                presentation: camPres
            ),
            RecordingComponent(
                role: .microphone,
                name: "Shure MV7",
                filePath: "Media/ScreenRecordings/webcam/Mic.m4a",
                duration: 8.5,
                sourceID: "mic-shure"
            )
        ]
        context.insert(webcamTake)

        #expect(webcamTake.isWebcamTake)
        #expect(webcamTake.primary?.role == .camera)
        #expect(webcamTake.microphoneComponent?.name == "Shure MV7")
        #expect(webcamTake.formatSummary == "1920 × 1080 · 30 fps")

        let sequence = SequenceProject(name: "Edit")
        sequence.timeline = Timeline(width: 1920, height: 1080, fps: 30)
        context.insert(sequence)

        let insertedIDs = try RecordingTimelineService.insert(take: webcamTake, into: sequence, at: 2.0)
        #expect(insertedIDs.count == 2)
        let videoClip = try #require(sequence.timeline.allClips.first { $0.source.kind == .video })
        let audioClip = try #require(sequence.timeline.allClips.first { $0.source.kind == .audio })
        #expect(videoClip.recording?.role == .camera)
        #expect(videoClip.recording?.cameraFillsFrame == true)
        #expect(videoClip.linkGroupID != nil && videoClip.linkGroupID == audioClip.linkGroupID)
        #expect(videoClip.start == 2.0 && audioClip.start == 2.0)

        // Preview timeline for webcam take picks the camera fps & keeps full-frame camera.
        let preview = try RecordingTimelineService.previewTimeline(webcamTake)
        #expect(preview.fps == 30)
        #expect(preview.allClips.first { $0.source.kind == .video }?.recording?.cameraFillsFrame == true)

        // 2. Silent webcam take inserts only the full-frame camera clip (no audio clip).
        let silentTake = RecordingTake(name: "Silent Webcam Take")
        silentTake.project = webcamProject
        silentTake.duration = 4.0
        silentTake.components = [
            RecordingComponent(
                role: .camera,
                name: "Insta360 Link 2 Pro",
                filePath: "Media/ScreenRecordings/silent/Camera.mov",
                duration: 4.0,
                width: 1280,
                height: 720,
                fps: 30,
                captureFormat: CameraCaptureFormat(width: 1280, height: 720, fps: 30),
                sourceID: "cam-link",
                presentation: camPres
            )
        ]
        context.insert(silentTake)
        let silentSeq = SequenceProject(name: "Silent Edit")
        silentSeq.timeline = Timeline(width: 1280, height: 720, fps: 30)
        context.insert(silentSeq)
        let silentIDs = try RecordingTimelineService.insert(take: silentTake, into: silentSeq, at: 0)
        #expect(silentIDs.count == 1)
        #expect(silentSeq.timeline.allClips.allSatisfy { $0.source.kind == .video })

        // 3. Screen + Camera take preserves overlay camera presentation (cameraFillsFrame == false).
        let screenProject = ScreenRecordingProject(name: "Screen Project")
        context.insert(screenProject)
        var screenPres = RecordingClipPresentation(); screenPres.role = .screen
        var pipPres = RecordingClipPresentation(); pipPres.role = .camera; pipPres.cameraFillsFrame = false
        let screenTake = RecordingTake(name: "Screen + Cam")
        screenTake.project = screenProject
        screenTake.duration = 5.0
        screenTake.components = [
            RecordingComponent(role: .screen, name: "Main Display", filePath: "Media/ScreenRecordings/s/Screen.mov", duration: 5.0, width: 1920, height: 1080, sourceID: "disp-1", presentation: screenPres),
            RecordingComponent(role: .camera, name: "FaceTime HD", filePath: "Media/ScreenRecordings/s/Cam.mov", duration: 5.0, width: 1280, height: 720, sourceID: "cam-1", presentation: pipPres)
        ]
        context.insert(screenTake)
        #expect(!screenTake.isWebcamTake)
        let screenSeq = SequenceProject(name: "Screen Edit")
        screenSeq.timeline = Timeline(width: 1920, height: 1080, fps: 60)
        context.insert(screenSeq)
        _ = try RecordingTimelineService.insert(take: screenTake, into: screenSeq, at: 0)
        let overlayCamClip = try #require(screenSeq.timeline.allClips.first { $0.recording?.role == .camera })
        #expect(overlayCamClip.recording?.cameraFillsFrame == false, "Screen+camera takes must preserve PiP camera overlay")
    }

    @Test func frameDurationClampsToDiscreteUVCRangesWithoutException() throws {
        // Exact discrete ranges reported by Insta360 Link 2 Pro on macOS UVC driver:
        let uvc60 = CMTime(value: 1_000_000, timescale: 60_000_240)
        let uvc30 = CMTime(value: 1_000_000, timescale: 30_000_030)
        let discreteRanges = [
            SharedWebcamCameraCapture.FrameRateRangeSpec(
                minFrameRate: 60.00024,
                maxFrameRate: 60.00024,
                minFrameDuration: uvc60,
                maxFrameDuration: uvc60
            ),
            SharedWebcamCameraCapture.FrameRateRangeSpec(
                minFrameRate: 30.00003,
                maxFrameRate: 30.00003,
                minFrameDuration: uvc30,
                maxFrameDuration: uvc30
            )
        ]

        let resolved30 = try #require(
            SharedWebcamCameraCapture.resolvedFrameDuration(forTargetFPS: 30, in: discreteRanges)
        )
        #expect(CMTimeCompare(resolved30, uvc30) == 0, "30 fps must clamp to exact discrete UVC range 1000000/30000030")

        let resolved60 = try #require(
            SharedWebcamCameraCapture.resolvedFrameDuration(forTargetFPS: 60, in: discreteRanges)
        )
        #expect(CMTimeCompare(resolved60, uvc60) == 0, "60 fps must clamp to exact discrete UVC range 1000000/60000240")

        // NTSC 29.97 discrete range
        let ntsc = CMTime(value: 1001, timescale: 30_000)
        let ntscRanges = [
            SharedWebcamCameraCapture.FrameRateRangeSpec(
                minFrameRate: 29.97,
                maxFrameRate: 29.97,
                minFrameDuration: ntsc,
                maxFrameDuration: ntsc
            )
        ]
        let resolvedNTSC = try #require(
            SharedWebcamCameraCapture.resolvedFrameDuration(forTargetFPS: 30, in: ntscRanges)
        )
        #expect(CMTimeCompare(resolvedNTSC, ntsc) == 0)

        // Continuous range [15..60] keeps exact 1/30
        let continuousRanges = [
            SharedWebcamCameraCapture.FrameRateRangeSpec(
                minFrameRate: 15.0,
                maxFrameRate: 60.0,
                minFrameDuration: CMTime(value: 1, timescale: 60),
                maxFrameDuration: CMTime(value: 1, timescale: 15)
            )
        ]
        let resolvedContinuous = try #require(
            SharedWebcamCameraCapture.resolvedFrameDuration(forTargetFPS: 30, in: continuousRanges)
        )
        #expect(CMTimeCompare(resolvedContinuous, CMTime(value: 1, timescale: 30)) == 0)

        // Unsupported fps returns nil rather than throwing
        #expect(SharedWebcamCameraCapture.resolvedFrameDuration(forTargetFPS: 120, in: discreteRanges) == nil)
    }

    @Test func webcamRecordingPresentsDedicatedHiddenTitleBarWindowNotSheet() throws {
        let setup = RecordingSetup.shared
        let windows = RecordingWindows.shared
        let oldPending = setup.pending
        let oldPresented = setup.isPresented
        defer {
            windows.hideToolbar()
            setup.pending = oldPending
            setup.setPresentedForTesting(oldPresented)
        }

        var settings = RecordingSettings()
        settings.sourceKind = .webcam
        setup.pending = settings
        setup.setPresentedForTesting(true)

        windows.showSetup()

        let window = try #require(windows.webcamWindowForTesting)
        #expect(windows.isWebcamWindowVisible)
        #expect(window.styleMask.contains(.titled))
        #expect(window.styleMask.contains(.closable))
        #expect(window.styleMask.contains(.miniaturizable))
        #expect(window.styleMask.contains(.resizable))
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.titleVisibility == .hidden)
        #expect(window.titlebarAppearsTransparent)
        #expect(window.level == .normal)
        #expect(window.sheetParent == nil)
    }

    @Test func startupFailurePrecedenceMultiInputFailuresAndCadenceTokenRecovery() async throws {
        let session = RecordingSession.shared
        let preview = WebcamPreviewController.shared
        defer {
            session.resetWebcamTestState()
            preview.resetSampleCountersForTesting()
            preview.setPreviewStateForTesting(cameraID: nil, requestedFormat: nil, actualFormat: nil, ready: false)
        }

        var settings = RecordingSettings()
        settings.sourceKind = .webcam
        settings.setWebcamCamera(id: "cam-1", name: "Link 2 Pro")
        settings.setWebcamMicrophone(id: "mic-1", name: "Desk Mic")
        let format30 = CameraCaptureFormat(width: 1920, height: 1080, fps: 30, exactFPS: 30.00003)
        settings.webcamFormat = format30
        let project = ScreenRecordingProject(name: "Dual Failure Test")

        // 1. Startup failure precedence: even if both video and audio report ready, an input failure throws.
        session.configureWebcamStateForTesting(phase: .preparing, settings: settings, directory: nil, project: project, hasStarted: false, activeFormat: format30)
        session.simulateWebcamInputFailureForTesting(deviceID: "cam-1", message: "Dropped right after first frame", isCamera: true)
        #expect(throws: Error.self) {
            _ = try session.evaluateWebcamStartupReadiness(videoReady: true, audioReady: true)
        }

        // 2. Dual/cascading failures: camera fails, then mic fails while paused -> BOTH tracked and BOTH must recover.
        session.configureWebcamStateForTesting(phase: .recording, settings: settings, directory: nil, project: project, hasStarted: true, activeFormat: format30)
        session.simulateWebcamInputFailureForTesting(deviceID: "cam-1", message: "USB unplugged", isCamera: true)
        session.simulateWebcamInputFailureForTesting(deviceID: "mic-1", message: "Hub unplugged", isCamera: false)
        #expect(session.phase == .paused)
        #expect(session.failedInputs.count == 2)
        #expect(session.failedInputName?.contains("Link 2 Pro") == true)
        #expect(session.failedInputName?.contains("Desk Mic") == true)

        // First recovery attempt recovers camera, but mic fails to deliver samples -> camera clears, mic stays failed, remains paused.
        var attemptedIDs: [String] = []
        session.webcamRecoveryHook = { failedID, isCamera, _ in
            attemptedIDs.append(failedID)
            return isCamera
        }
        await session.reconnectFailedWebcamInput()
        #expect(attemptedIDs == ["cam-1", "mic-1"])
        #expect(session.phase == .paused)
        #expect(session.failedInputs.count == 1)
        #expect(session.failedInputs["mic-1"] != nil)

        // Second recovery attempt recovers mic -> clears remaining failure and resumes recording.
        attemptedIDs.removeAll()
        session.webcamRecoveryHook = { failedID, _, _ in
            attemptedIDs.append(failedID)
            return true
        }
        await session.reconnectFailedWebcamInput()
        #expect(attemptedIDs == ["mic-1"])
        #expect(session.failedInputs.isEmpty)
        #expect(session.phase == .recording)

        // 3. Token & cadence verification: stale session tokens and mismatched FPS are rejected.
        preview.resetSampleCountersForTesting(cameraToken: 10, microphoneToken: 20)
        preview.setPreviewStateForTesting(
            cameraID: "cam-1",
            requestedFormat: format30,
            actualFormat: CameraCaptureFormat(width: 1920, height: 1080, fps: 60, exactFPS: 60.0),
            ready: true
        )
        // Same dimensions (1920x1080) but wrong cadence (60 vs 30) must NOT satisfy recovery.
        let wrongCadenceTask = Task {
            await preview.waitForFreshCameraSample(
                expectedDimensions: (1920, 1080),
                expectedFPS: 30.00003,
                timeout: 0.12,
                expectedSessionToken: 10
            )
        }
        try await Task.sleep(for: .milliseconds(20))
        preview.simulateFreshVideoFrameForTesting(width: 1920, height: 1080, sessionToken: 10)
        #expect(await wrongCadenceTask.value == false, "Same-size camera returning at 60 fps must not resume a 30 fps take")

        // Stale session token (9 != 10) must NOT satisfy recovery even when format & cadence match.
        preview.resetSampleCountersForTesting(cameraToken: 10, microphoneToken: 20)
        preview.setPreviewStateForTesting(cameraID: "cam-1", requestedFormat: format30, actualFormat: format30, ready: true)
        let tokenCheckTask = Task {
            await preview.waitForFreshCameraSample(
                expectedDimensions: (1920, 1080),
                expectedFPS: 30.00003,
                timeout: 0.25,
                expectedSessionToken: 10
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        preview.simulateFreshVideoFrameForTesting(width: 1920, height: 1080, sessionToken: 9) // stale token
        try await Task.sleep(for: .milliseconds(35))
        preview.simulateFreshVideoFrameForTesting(width: 1920, height: 1080, sessionToken: 10) // current token
        #expect(await tokenCheckTask.value == true)
    }

    @Test func formatChangeDuringPendingCameraSwitchReconcilesAdapterFromActualState() async throws {
        let sources = RecordingSources.shared
        let setup = RecordingSetup.shared
        let oldCameras = sources.cameras
        let oldPending = setup.pending
        let oldOps = setup.webcamSwitchOperations
        defer {
            sources.cameras = oldCameras
            setup.pending = oldPending
            setup.webcamSwitchOperations = oldOps
        }

        let fmt1080 = CameraCaptureFormat(width: 1920, height: 1080, fps: 30)
        let fmt720 = CameraCaptureFormat(width: 1280, height: 720, fps: 30)
        sources.cameras = [
            RecordingSource(id: "cam-a", name: "Link 2 Pro A", kind: "camera", supportedFormats: [fmt1080, fmt720]),
            RecordingSource(id: "cam-b", name: "Link 2 Pro B", kind: "camera", supportedFormats: [fmt1080, fmt720])
        ]

        var settings = RecordingSettings()
        settings.sourceKind = .webcam
        settings.setWebcamCamera(id: "cam-a", name: "Link 2 Pro A")
        settings.webcamFormat = fmt1080
        setup.pending = settings

        // Case 1: Format change arrives BEFORE pending camera switch detaches cam-a.
        var attachedID: String? = "cam-a"
        var log: [String] = []
        setup.webcamSwitchOperations = WebcamSwitchOperations(
            attachedCameraID: { attachedID },
            detachAdapter: { _ in
                log.append("detach:\(attachedID ?? "nil")")
                attachedID = nil
                try? await Task.sleep(for: .milliseconds(15))
            },
            selectPreviewCamera: { id, fmt in
                log.append("preview:\(id)@\(fmt?.height ?? 0)")
                try? await Task.sleep(for: .milliseconds(25))
            },
            stopPreviewCamera: { log.append("stopPreview") },
            attachAdapter: { source in
                attachedID = source?.id
                log.append("attach:\(source?.id ?? "nil")")
            },
            updateCaptureContext: { _, _ in }
        )

        setup.selectWebcamCamera(id: "cam-b")
        // Immediately change format before the switch task begins detaching cam-a.
        setup.selectWebcamFormat(fmt720)
        await setup.waitForWebcamSwitchForTesting()
        #expect(attachedID == "cam-b", "Old adapter cam-a must be detached and final camera cam-b attached")
        #expect(log.contains("detach:cam-a"))
        #expect(log.contains("preview:cam-b@720"))
        #expect(log.last == "attach:cam-b")

        // Case 2: Format change arrives AFTER pending camera switch already detached cam-a (while preview is switching).
        attachedID = "cam-b"
        log.removeAll()
        setup.selectWebcamCamera(id: "cam-a")
        try await Task.sleep(for: .milliseconds(22)) // after detach (15ms), mid-preview (25ms)
        #expect(attachedID == nil)
        setup.selectWebcamFormat(fmt720)
        await setup.waitForWebcamSwitchForTesting()
        #expect(attachedID == "cam-a", "Format change superseding mid-preview must still attach final camera cam-a")
        #expect(log.last == "attach:cam-a")
    }

    @Test func appliedFractionalFrameRateFlowsThroughFormatWriterAndSavedTakeMetadata() throws {
        // 1. NTSC 29.97 (1001/30000) applied duration preserves exact fractional rate and label.
        let ntscDuration = CMTime(value: 1001, timescale: 30_000)
        let ntscRange = SharedWebcamCameraCapture.FrameRateRangeSpec(
            minFrameRate: 29.97002997,
            maxFrameRate: 29.97002997,
            minFrameDuration: ntscDuration,
            maxFrameDuration: ntscDuration
        )
        let ntscApplied = SharedWebcamCameraCapture.appliedCaptureFormat(
            width: 1920,
            height: 1080,
            requestedFPS: 30,
            appliedFrameDuration: ntscDuration,
            supportedRanges: [ntscRange]
        )
        #expect(ntscApplied.format.fps == 30)
        #expect(abs((ntscApplied.format.exactFPS ?? 0) - (30_000.0 / 1001.0)) < 0.0001)
        #expect(ntscApplied.format.displayLabel == "1920 × 1080 · 29.97 fps")
        #expect(abs(ntscApplied.format.nominalFrameDurationSeconds - (1001.0 / 30_000.0)) < 0.000001)

        // 2. Discrete UVC 30.00003 (1000000/30000030) preserves exact rate for writer & saved metadata.
        let uvcDuration = CMTime(value: 1_000_000, timescale: 30_000_030)
        let uvcApplied = SharedWebcamCameraCapture.appliedCaptureFormat(
            width: 1920,
            height: 1080,
            requestedFPS: 30,
            appliedFrameDuration: uvcDuration,
            supportedRanges: []
        )
        #expect(abs((uvcApplied.format.exactFPS ?? 0) - 30.00003) < 0.00001)

        // 3. Dimensions-only fallback (resolved duration == nil) uses closest supported range instead of claiming requested 60 fps.
        let fallbackRange = SharedWebcamCameraCapture.FrameRateRangeSpec(
            minFrameRate: 24.0,
            maxFrameRate: 24.0,
            minFrameDuration: CMTime(value: 1, timescale: 24),
            maxFrameDuration: CMTime(value: 1, timescale: 24)
        )
        let fallbackApplied = SharedWebcamCameraCapture.appliedCaptureFormat(
            width: 3840,
            height: 2160,
            requestedFPS: 60,
            appliedFrameDuration: nil,
            activeDeviceFrameDuration: nil,
            supportedRanges: [fallbackRange]
        )
        #expect(fallbackApplied.format.fps == 24)
        #expect(fallbackApplied.format.exactFPS == 24.0)
        #expect(fallbackApplied.format.displayLabel == "3840 × 2160 · 24 fps")

        // 4. Take finalization preserves unrounded fractional Double in RecordingComponent.fps and RecordingTake.formatSummary.
        let finalized = RecordingSession.finalizedCameraMetadata(
            existingFormat: ntscApplied.format,
            existingFPS: ntscApplied.format.effectiveFPS,
            fallbackFPS: 30,
            width: 1920,
            height: 1080
        )
        #expect(abs(finalized.fps - (30_000.0 / 1001.0)) < 0.0001)
        #expect(finalized.format.displayLabel == "1920 × 1080 · 29.97 fps")

        let take = RecordingTake(name: "NTSC Take")
        take.components = [
            RecordingComponent(
                role: .camera,
                name: "Link 2 Pro",
                filePath: "Media/Camera.mov",
                duration: 5.0,
                width: 1920,
                height: 1080,
                fps: finalized.fps,
                captureFormat: finalized.format,
                sourceID: "cam-link"
            )
        ]
        #expect(take.formatSummary == "1920 × 1080 · 29.97 fps")
    }

    @Test func webcamWindowCloseDuringPreparingCancelsSetupAndDisablesBackgroundDrag() async throws {
        let setup = RecordingSetup.shared
        let session = RecordingSession.shared
        let windows = RecordingWindows.shared
        let oldPending = setup.pending
        let oldPresented = setup.isPresented
        defer {
            windows.hideToolbar()
            session.resetWebcamTestState()
            setup.pending = oldPending
            setup.setPresentedForTesting(oldPresented)
        }

        var settings = RecordingSettings()
        settings.sourceKind = .webcam
        settings.setWebcamCamera(id: "cam-1", name: "Link 2 Pro")
        setup.pending = settings
        setup.setPresentedForTesting(true)
        setup.startRefreshLoopForTesting()
        session.configureWebcamStateForTesting(phase: .preparing, settings: settings, directory: nil, project: nil, hasStarted: false)

        windows.showSetup()
        let window = try #require(windows.webcamWindowForTesting)
        #expect(!window.isMovableByWindowBackground, "Background drag must stay off so D-pad hold gestures never move the window")
        #expect(windows.isWebcamWindowVisible)
        #expect(setup.isRefreshActiveForTesting)

        // Closing the window while Preparing must cancel RecordingSetup (stopping refreshTask) and keep the window closed.
        let shouldClose = window.delegate?.windowShouldClose?(window)
        #expect(shouldClose == false)
        #expect(!setup.isPresented)
        #expect(!setup.isRefreshActiveForTesting)
        #expect(!windows.isWebcamWindowVisible)

        try await Task.sleep(for: .milliseconds(150))
        #expect(!windows.isWebcamWindowVisible, "Window must not reopen after cancelling during Preparing")
        #expect(!setup.isPresented)
    }
}
