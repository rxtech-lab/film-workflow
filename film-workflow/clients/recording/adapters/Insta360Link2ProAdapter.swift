import AppKit
import Foundation
import IOKit
import IOKit.usb
import OSLog

private let insta360AdapterLogger = Logger(subsystem: "rxlab.film-workflow", category: "CameraControl")

/// USB Video Class (UVC 1.5) Camera Terminal constants.
nonisolated enum UVCControlConstants {
    static let setCur: UInt8 = 0x01
    static let getCur: UInt8 = 0x81
    static let getMin: UInt8 = 0x82
    static let getMax: UInt8 = 0x83
    static let getRes: UInt8 = 0x84
    static let getInfo: UInt8 = 0x86
    static let getDef: UInt8 = 0x87

    static let cameraTerminalID: UInt8 = 0x01
    static let ctZoomAbsoluteControl: UInt8 = 0x0B
    static let ctPanTiltAbsoluteControl: UInt8 = 0x0D
    static let ctPanTiltRelativeControl: UInt8 = 0x0E

    static let requestTypeClassInterfaceOut: UInt8 = 0x21
    static let requestTypeClassInterfaceIn: UInt8 = 0xA1

    static let videoInterfaceClass: Int = 0x0E
    static let videoControlSubClass: Int = 0x01
}

nonisolated struct UVCMatchInfo: Codable, Hashable, Sendable {
    var vendorID: UInt16
    var productID: UInt16
    var locationID: UInt32
    var firmwareVersion: String
    var productName: String
    var videoControlInterfaceNumber: UInt8
}

/// Abstract UVC control transport so hardware IOKit calls and unit tests share
/// the exact same adapter protocol, capability probing, and arbitration logic.
nonisolated protocol UVCDeviceTransport: AnyObject, Sendable {
    var matchInfo: UVCMatchInfo? { get }
    func open(identity: USBDeviceIdentity, deviceName: String) throws -> UVCMatchInfo
    func close()
    func controlRequest(request: UInt8, selector: UInt8, unitID: UInt8, data: inout [UInt8], isRead: Bool) throws
}

/// Live macOS IOKit USB transport matching an AVFoundation camera's physical
/// USB locationID + VID + PID and issuing UVC VideoControl class requests.
nonisolated final class IOKitUVCTransport: UVCDeviceTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var deviceInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface>?>?
    private var _matchInfo: UVCMatchInfo?

    var matchInfo: UVCMatchInfo? {
        lock.lock(); defer { lock.unlock() }
        return _matchInfo
    }

    deinit { close() }

    func open(identity: USBDeviceIdentity, deviceName: String) throws -> UVCMatchInfo {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()

        guard let matching = IOServiceMatching(kIOUSBDeviceClassName) else {
            throw CameraControlError.transportFailed("Could not create USB device matching dictionary.")
        }
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else {
            throw CameraControlError.transportFailed("Failed to enumerate USB devices (0x\(String(kr, radix: 16))).")
        }
        defer { IOObjectRelease(iterator) }

        struct Candidate {
            let service: io_service_t
            let vid: UInt16
            let pid: UInt16
            let location: UInt32
            let firmware: String
            let name: String
        }

        var candidates: [Candidate] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }

            let vid = Self.uint16Property(service, key: kUSBVendorID)
            let pid = Self.uint16Property(service, key: kUSBProductID)
            let loc = Self.uint32Property(service, key: "locationID")
            let bcd = Self.uint16Property(service, key: kUSBDeviceReleaseNumber) ?? 0
            let name = Self.stringProperty(service, key: kUSBProductString) ?? Self.stringProperty(service, key: "USB Product Name") ?? ""

            var matches = false
            if let targetLoc = identity.locationID, let targetVID = identity.vendorID, let targetPID = identity.productID {
                matches = (loc == targetLoc && vid == targetVID && pid == targetPID)
            } else if let targetVID = identity.vendorID, let targetPID = identity.productID {
                matches = (vid == targetVID && pid == targetPID)
            } else if let targetVID = identity.vendorID {
                matches = (vid == targetVID)
            } else if !name.isEmpty, name.localizedCaseInsensitiveContains(deviceName) || deviceName.localizedCaseInsensitiveContains(name) {
                matches = true
            }

            if matches, let vid, let pid {
                let major = (bcd >> 8) & 0xFF
                let minor = bcd & 0xFF
                let fw = String(format: "%x.%02x", major, minor)
                candidates.append(Candidate(service: service, vid: vid, pid: pid, location: loc ?? 0, firmware: fw, name: name))
            } else {
                IOObjectRelease(service)
            }
        }

        defer {
            for candidate in candidates { IOObjectRelease(candidate.service) }
        }

        guard !candidates.isEmpty else {
            throw CameraControlError.deviceNotFound("Physical USB device for \(deviceName) was not found.")
        }
        if candidates.count > 1 {
            throw CameraControlError.ambiguousUSBDevice("Multiple identical USB cameras matched \(deviceName) without a unique USB location ID.")
        }

        let matched = candidates[0]
        let vcInterface = Self.findVideoControlInterfaceNumber(for: matched.service) ?? 0
        let pluginType = CFUUIDGetConstantUUIDWithBytes(nil, 0x9D, 0xC7, 0xB7, 0x80, 0x9E, 0xC0, 0x11, 0xD4, 0xA5, 0x4F, 0x00, 0x0A, 0x27, 0x05, 0x28, 0x61)
        let clientType = CFUUIDGetConstantUUIDWithBytes(nil, 0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4, 0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F)
        let deviceInterfaceUUID = CFUUIDGetConstantUUIDWithBytes(nil, 0x5C, 0x81, 0x87, 0xD0, 0x9E, 0xF3, 0x11, 0xD4, 0x8B, 0x45, 0x00, 0x0A, 0x27, 0x05, 0x28, 0x61)

        var plugInInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let plugInResult = IOCreatePlugInInterfaceForService(matched.service, pluginType, clientType, &plugInInterface, &score)
        guard plugInResult == KERN_SUCCESS, let plugIn = plugInInterface else {
            throw CameraControlError.transportFailed("Could not open USB plugin interface for \(deviceName).")
        }
        defer { _ = plugIn.pointee?.pointee.Release(plugIn) }

        var rawDeviceInterface: LPVOID?
        let queryResult = plugIn.pointee?.pointee.QueryInterface(plugIn, CFUUIDGetUUIDBytes(deviceInterfaceUUID), &rawDeviceInterface)
        guard queryResult == S_OK, let rawDeviceInterface else {
            throw CameraControlError.transportFailed("Could not query USB device interface for \(deviceName).")
        }

        self.deviceInterface = rawDeviceInterface.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface>?.self)
        let info = UVCMatchInfo(
            vendorID: matched.vid,
            productID: matched.pid,
            locationID: matched.location,
            firmwareVersion: matched.firmware,
            productName: matched.name.isEmpty ? deviceName : matched.name,
            videoControlInterfaceNumber: vcInterface
        )
        _matchInfo = info
        return info
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    private func closeLocked() {
        if let dev = deviceInterface {
            _ = dev.pointee?.pointee.Release(dev)
            deviceInterface = nil
        }
        _matchInfo = nil
    }

    func controlRequest(request: UInt8, selector: UInt8, unitID: UInt8, data: inout [UInt8], isRead: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let dev = deviceInterface, let info = _matchInfo else {
            throw CameraControlError.notAttached
        }
        let result: kern_return_t = data.withUnsafeMutableBytes { buffer in
            var req = IOUSBDevRequest(
                bmRequestType: isRead ? UVCControlConstants.requestTypeClassInterfaceIn : UVCControlConstants.requestTypeClassInterfaceOut,
                bRequest: request,
                wValue: UInt16(selector) << 8,
                wIndex: (UInt16(unitID) << 8) | UInt16(info.videoControlInterfaceNumber),
                wLength: UInt16(buffer.count),
                pData: buffer.baseAddress,
                wLenDone: 0
            )
            return dev.pointee?.pointee.DeviceRequest(dev, &req) ?? KERN_FAILURE
        }
        guard result == KERN_SUCCESS else {
            insta360AdapterLogger.error("CAMERA: UVC controlRequest failed req=0x\(String(request, radix: 16), privacy: .public) sel=0x\(String(selector, radix: 16), privacy: .public) kr=0x\(String(result, radix: 16), privacy: .public)")
            throw CameraControlError.transportFailed("UVC control request 0x\(String(request, radix: 16)) on selector 0x\(String(selector, radix: 16)) failed (0x\(String(result, radix: 16))).")
        }
    }

    private static func uint16Property(_ service: io_service_t, key: String) -> UInt16? {
        guard let ref = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let number = ref as? NSNumber else { return nil }
        return number.uint16Value
    }

    private static func uint32Property(_ service: io_service_t, key: String) -> UInt32? {
        guard let ref = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let number = ref as? NSNumber else { return nil }
        return number.uint32Value
    }

    private static func stringProperty(_ service: io_service_t, key: String) -> String? {
        guard let ref = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else { return nil }
        return ref as? String
    }

    private static func findVideoControlInterfaceNumber(for deviceService: io_service_t) -> UInt8? {
        var childIterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(deviceService, kIOServicePlane, &childIterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(childIterator) }
        while true {
            let child = IOIteratorNext(childIterator)
            guard child != 0 else { break }
            defer { IOObjectRelease(child) }
            let cls = (IORegistryEntryCreateCFProperty(child, kUSBInterfaceClass as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
            let sub = (IORegistryEntryCreateCFProperty(child, kUSBInterfaceSubClass as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
            if cls == UVCControlConstants.videoInterfaceClass, sub == UVCControlConstants.videoControlSubClass {
                if let num = (IORegistryEntryCreateCFProperty(child, kUSBInterfaceNumber as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.uint8Value {
                    return num
                }
            }
        }
        return nil
    }
}

/// Hardware control adapter for Insta360 Link 2 Pro / Link 2C Pro physical USB cameras.
/// Probes advertised USB Video Class controls at attach time, gates every exposed UI
/// control on both advertised UVC support AND a passing signed-build trial result,
/// serializes commands with generation-token cancellation, stops held movement on
/// release/detach, and logs hardware trial diagnostics.
nonisolated final class Insta360Link2ProAdapter: CameraControlAdapter, @unchecked Sendable {
    let deviceID: String
    let deviceName: String
    let modelID: String?
    let hardwareModel: CameraHardwareModel
    private let identity: USBDeviceIdentity
    private let transport: any UVCDeviceTransport
    private let trialGate: CameraHardwareTrialGate
    private let linkControllerDetector: @Sendable () -> Bool
    private let queue = DispatchQueue(label: "rx.recording.adapter.insta360", qos: .userInitiated)
    private let stateLock = NSLock()

    private var _capabilities = CameraControlCapabilities()
    private var _attached = false
    private var _isMoving = false
    private var _commandGeneration: UInt64 = 0
    private var _matchInfo: UVCMatchInfo?
    private var _trialEntries: [CameraHardwareTrialEntry] = []
    private var _activeFormatLabel: String = ""
    private var _recordingActive: Bool = false

    // Queried UVC ranges
    private var panMinRaw: Int32 = -522_000, panMaxRaw: Int32 = 522_000, panResRaw: Int32 = 3_600, panDefRaw: Int32 = 0
    private var tiltMinRaw: Int32 = -324_000, tiltMaxRaw: Int32 = 360_000, tiltResRaw: Int32 = 3_600, tiltDefRaw: Int32 = 0
    private var lastPanRaw: Int32 = 0, lastTiltRaw: Int32 = 0
    private var smoothPanRaw: Double = 0, smoothTiltRaw: Double = 0
    private var smoothTimer: DispatchSourceTimer?
    private var isTrackingVelocityMode = false
    private var trackingPanMotion = Insta360Link2ProAdapter.makeTrackingMotion(maxAccelDegrees: 70)
    private var trackingTiltMotion = Insta360Link2ProAdapter.makeTrackingMotion(maxAccelDegrees: 50)
    private var trackingTargetPanRate: Double = 0
    private var trackingTargetTiltRate: Double = 0
    private var trackingLastUpdateTime: CFAbsoluteTime = 0
    private var zoomMinRaw: UInt16 = 100, zoomMaxRaw: UInt16 = 400, zoomResRaw: UInt16 = 10

    deinit {
        cancelSmoothTimer()
    }

    var capabilities: CameraControlCapabilities {
        stateLock.lock(); defer { stateLock.unlock() }
        return _capabilities
    }

    init(
        source: RecordingSource,
        transport: (any UVCDeviceTransport)? = nil,
        trialGate: CameraHardwareTrialGate = .production,
        linkControllerDetector: (@Sendable () -> Bool)? = nil
    ) {
        self.deviceID = source.id
        self.deviceName = source.name
        self.modelID = source.modelID
        let parsedIdentity = USBDeviceIdentity.parse(uniqueID: source.id, modelID: source.modelID)
        self.identity = parsedIdentity
        self.hardwareModel = CameraHardwareModel.classify(name: source.name, modelID: source.modelID, productID: parsedIdentity.productID)
        self.transport = transport ?? IOKitUVCTransport()
        self.trialGate = trialGate
        self.linkControllerDetector = linkControllerDetector ?? { Self.isLinkControllerRunning() }
    }

    func updateCaptureContext(format: String?, recordingActive: Bool) async {
        stateLock.withLock {
            _activeFormatLabel = format ?? ""
            _recordingActive = recordingActive
        }
    }

    func attach() async throws -> CameraControlCapabilities {
        let generation = nextGeneration()
        return try await runOnQueue(generation: generation) { [self] in
            let match = try transport.open(identity: identity, deviceName: deviceName)
            let trial = trialGate.result(for: hardwareModel)
            insta360AdapterLogger.info("CAMERA: Insta360 attach opened vid=0x\(String(match.vendorID, radix: 16), privacy: .public) pid=0x\(String(match.productID, radix: 16), privacy: .public) loc=0x\(String(match.locationID, radix: 16), privacy: .public) vcIf=\(match.videoControlInterfaceNumber) model=\(hardwareModel.rawValue, privacy: .public) trialPanTilt=\(trial.panTiltVerified) trialStop=\(trial.stopVerified) trialCenter=\(trial.centerVerified) trialZoom=\(trial.zoomVerified)")
            var caps = CameraControlCapabilities()
            var gaps: [String] = []

            var probedRelativePanTilt = false
            var probedAbsolutePanTilt = false
            var probedZoom = false
            var probedPanRange: CameraControlRange?
            var probedTiltRange: CameraControlRange?
            var probedZoomRange: CameraControlRange?

            // 1. Probe Relative Pan/Tilt (CT_PANTILT_RELATIVE_CONTROL 0x0E)
            if let relInfo = try? queryControlInfo(selector: UVCControlConstants.ctPanTiltRelativeControl),
               (relInfo & 0x02) != 0 {
                probedRelativePanTilt = true
                recordTrial(match: match, feature: "probe.panTiltRelative", result: "advertised (info=0x\(String(relInfo, radix: 16)))")
            } else {
                recordTrial(match: match, feature: "probe.panTiltRelative", result: "unavailable")
            }

            // 2. Probe Absolute Pan/Tilt (CT_PANTILT_ABSOLUTE_CONTROL 0x0D)
            if let absInfo = try? queryControlInfo(selector: UVCControlConstants.ctPanTiltAbsoluteControl),
               (absInfo & 0x02) != 0,
               let minPair = try? readPanTiltPair(request: UVCControlConstants.getMin),
               let maxPair = try? readPanTiltPair(request: UVCControlConstants.getMax) {
                panMinRaw = minPair.pan; tiltMinRaw = minPair.tilt
                panMaxRaw = maxPair.pan; tiltMaxRaw = maxPair.tilt
                if let resPair = try? readPanTiltPair(request: UVCControlConstants.getRes) {
                    panResRaw = max(1, resPair.pan); tiltResRaw = max(1, resPair.tilt)
                }
                if let defPair = try? readPanTiltPair(request: UVCControlConstants.getDef) {
                    panDefRaw = defPair.pan; tiltDefRaw = defPair.tilt
                } else {
                    panDefRaw = 0; tiltDefRaw = 0
                }
                if let curPair = try? readPanTiltPair(request: UVCControlConstants.getCur) {
                    lastPanRaw = curPair.pan; lastTiltRaw = curPair.tilt
                }
                probedAbsolutePanTilt = true
                probedPanRange = CameraControlRange(
                    min: Double(panMinRaw) / 3600.0,
                    max: Double(panMaxRaw) / 3600.0,
                    step: max(0.5, Double(panResRaw) / 3600.0),
                    unit: "°"
                )
                probedTiltRange = CameraControlRange(
                    min: Double(tiltMinRaw) / 3600.0,
                    max: Double(tiltMaxRaw) / 3600.0,
                    step: max(0.5, Double(tiltResRaw) / 3600.0),
                    unit: "°"
                )
                recordTrial(match: match, feature: "probe.panTiltAbsolute", result: "advertised pan=[\(panMinRaw)...\(panMaxRaw)] tilt=[\(tiltMinRaw)...\(tiltMaxRaw)]")
            } else {
                recordTrial(match: match, feature: "probe.panTiltAbsolute", result: "unavailable")
            }

            // 3. Probe Absolute Zoom (CT_ZOOM_ABSOLUTE_CONTROL 0x0B)
            if let zoomInfo = try? queryControlInfo(selector: UVCControlConstants.ctZoomAbsoluteControl),
               (zoomInfo & 0x02) != 0,
               let minZ = try? readUInt16(request: UVCControlConstants.getMin, selector: UVCControlConstants.ctZoomAbsoluteControl),
               let maxZ = try? readUInt16(request: UVCControlConstants.getMax, selector: UVCControlConstants.ctZoomAbsoluteControl),
               maxZ > minZ {
                zoomMinRaw = minZ
                zoomMaxRaw = maxZ
                zoomResRaw = max(1, (try? readUInt16(request: UVCControlConstants.getRes, selector: UVCControlConstants.ctZoomAbsoluteControl)) ?? 1)
                let ratioMax = max(1.1, Double(maxZ) / Double(max(1, minZ)))
                probedZoom = true
                probedZoomRange = CameraControlRange(min: 1.0, max: (ratioMax * 10).rounded() / 10, step: 0.1, unit: "×")
                recordTrial(match: match, feature: "probe.zoomAbsolute", result: "advertised raw=[\(minZ)...\(maxZ)]")
            } else {
                recordTrial(match: match, feature: "probe.zoomAbsolute", result: "unavailable")
            }

            // Gate each exposed control on BOTH advertised UVC support AND passing signed-build trial results.
            let probedPanTilt = probedRelativePanTilt || probedAbsolutePanTilt
            if probedPanTilt {
                if trial.panTiltVerified && trial.stopVerified {
                    caps.supportsPanTilt = true
                    caps.supportsRelativePanTilt = probedRelativePanTilt
                    caps.supportsAbsolutePanTilt = probedAbsolutePanTilt
                    caps.supportsVerifiedStop = true
                    caps.panRange = probedPanRange
                    caps.tiltRange = probedTiltRange
                } else {
                    gaps.append("Pan/tilt controls on \(hardwareModel.rawValue) are gated pending signed-build hardware movement and stop verification.")
                }
            } else {
                gaps.append("Pan and tilt UVC controls were not advertised by this camera.")
            }

            if probedAbsolutePanTilt {
                if trial.centerVerified {
                    caps.supportsCenter = true
                } else {
                    gaps.append("Center control on \(hardwareModel.rawValue) is gated pending signed-build hardware trial.")
                }
            } else {
                gaps.append("Absolute Center requires writable UVC Pan/Tilt Absolute control.")
            }

            if probedZoom {
                if trial.zoomVerified {
                    caps.supportsZoom = true
                    caps.zoomRange = probedZoomRange
                } else {
                    gaps.append("Zoom control on \(hardwareModel.rawValue) is gated pending signed-build hardware trial.")
                }
            } else {
                gaps.append("Optical/digital zoom UVC control was not advertised by this camera.")
            }

            // 4. Built-in AI tracking is vendor-specific and remains gated until a documented
            //    vendor XU control passes the signed-build hardware trial.
            caps.supportsBuiltInTrackingRead = false
            caps.supportsBuiltInTrackingToggle = false
            gaps.append("Camera built-in tracking is not exposed via standard UVC controls; disable it in Insta360 Link Controller before local follow.")
            caps.deliveryGaps = gaps
            caps.hardwareTrialStatus = trial.hasAnyVerifiedControl
                ? "\(trial.summary) (VID 0x\(String(match.vendorID, radix: 16)), PID 0x\(String(match.productID, radix: 16)), fw \(match.firmwareVersion))"
                : "Pending signed-build hardware trial for \(hardwareModel.rawValue) (VID 0x\(String(match.vendorID, radix: 16)), PID 0x\(String(match.productID, radix: 16)), fw \(match.firmwareVersion))"

            insta360AdapterLogger.info("CAMERA: Insta360 attach caps probedRel=\(probedRelativePanTilt) probedAbs=\(probedAbsolutePanTilt) probedZoom=\(probedZoom) -> supportsPanTilt=\(caps.supportsPanTilt) center=\(caps.supportsCenter) zoom=\(caps.supportsZoom) gaps=\(caps.deliveryGaps.joined(separator: " | "), privacy: .public)")
            stateLock.lock()
            _matchInfo = match
            _capabilities = caps
            _attached = true
            stateLock.unlock()
            return caps
        }
    }

    func detach() async {
        _ = nextGeneration()
        cancelSmoothTimer()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                let shouldStop: Bool
                let supportsRel: Bool
                stateLock.lock()
                shouldStop = _attached && _isMoving
                supportsRel = _capabilities.supportsRelativePanTilt
                _isMoving = false
                _attached = false
                _capabilities = .empty
                stateLock.unlock()

                if shouldStop && supportsRel {
                    var stopPayload: [UInt8] = [0, 0, 0, 0]
                    try? transport.controlRequest(
                        request: UVCControlConstants.setCur,
                        selector: UVCControlConstants.ctPanTiltRelativeControl,
                        unitID: UVCControlConstants.cameraTerminalID,
                        data: &stopPayload,
                        isRead: false
                    )
                }
                transport.close()
                continuation.resume()
            }
        }
    }

    func cancelPendingCommands() async {
        _ = nextGeneration()
        cancelSmoothTimer()
    }

    func readSettings() async throws -> CameraReadableSettings {
        let generation = currentGeneration()
        return try await runOnQueue(generation: generation) { [self] in
            let caps = try requireAttachedCapabilities()
            var result = CameraReadableSettings()
            if caps.supportsAbsolutePanTilt, let pair = try? readPanTiltPair(request: UVCControlConstants.getCur) {
                lastPanRaw = pair.pan; lastTiltRaw = pair.tilt
                result.pan = Double(pair.pan) / 3600.0
                result.tilt = Double(pair.tilt) / 3600.0
            }
            if caps.supportsZoom, let range = caps.zoomRange,
               let raw = try? readUInt16(request: UVCControlConstants.getCur, selector: UVCControlConstants.ctZoomAbsoluteControl) {
                let fraction = Double(Int(raw) - Int(zoomMinRaw)) / Double(max(1, Int(zoomMaxRaw) - Int(zoomMinRaw)))
                result.zoom = range.min + min(1, max(0, fraction)) * (range.max - range.min)
            }
            result.builtInTracking = caps.supportsBuiltInTrackingRead ? .inactive : .unchecked
            return result
        }
    }

    func startMove(direction: CameraMoveDirection, speed: Double) async throws {
        let generation = currentGeneration()
        try await runOnQueue(generation: generation) { [self] in
            let caps = try requireAttachedCapabilities()
            guard caps.supportsPanTilt else {
                throw CameraControlError.unsupported("Pan and tilt are not available on \(deviceName).")
            }
            let clampedSpeed = min(1.0, max(0.1, speed))
            if caps.supportsRelativePanTilt {
                let speedByte = UInt8(max(1, min(255, Int((clampedSpeed * 128).rounded()))))
                let panDir: Int8 = direction == .left ? -1 : direction == .right ? 1 : 0
                let tiltDir: Int8 = direction == .down ? -1 : direction == .up ? 1 : 0
                var payload: [UInt8] = [UInt8(bitPattern: panDir), panDir == 0 ? 0 : speedByte, UInt8(bitPattern: tiltDir), tiltDir == 0 ? 0 : speedByte]
                try transport.controlRequest(
                    request: UVCControlConstants.setCur,
                    selector: UVCControlConstants.ctPanTiltRelativeControl,
                    unitID: UVCControlConstants.cameraTerminalID,
                    data: &payload,
                    isRead: false
                )
                stateLock.lock(); _isMoving = true; stateLock.unlock()
                recordTrial(match: _matchInfo, feature: "move.\(direction.rawValue.lowercased())", result: "ok (relative)")
            } else if caps.supportsAbsolutePanTilt {
                try startSmoothAbsoluteMoveLocked(direction: direction, speed: clampedSpeed, generation: generation)
                recordTrial(match: _matchInfo, feature: "move.\(direction.rawValue.lowercased())", result: "ok (smooth absolute)")
            }
        }
    }

    func nudge(panDelta: Double, tiltDelta: Double) async throws {
        let generation = currentGeneration()
        let clampedPan = max(-1.0, min(1.0, panDelta))
        let clampedTilt = max(-1.0, min(1.0, tiltDelta))
        guard abs(clampedPan) > 0.001 || abs(clampedTilt) > 0.001 else { return }

        let useRelativePulse: Bool = stateLock.withLock { _capabilities.supportsRelativePanTilt && !_capabilities.supportsAbsolutePanTilt }

        if useRelativePulse {
            try await runOnQueue(generation: generation) { [self] in
                let caps = try requireAttachedCapabilities()
                guard caps.supportsPanTilt else {
                    throw CameraControlError.unsupported("Pan and tilt steering is not available on \(deviceName).")
                }
                let panDir: Int8 = clampedPan < -0.01 ? -1 : clampedPan > 0.01 ? 1 : 0
                let tiltDir: Int8 = clampedTilt < -0.01 ? -1 : clampedTilt > 0.01 ? 1 : 0
                let panSpeed = UInt8(max(1, min(120, Int((abs(clampedPan) * 100).rounded()))))
                let tiltSpeed = UInt8(max(1, min(120, Int((abs(clampedTilt) * 100).rounded()))))
                var payload: [UInt8] = [UInt8(bitPattern: panDir), panDir == 0 ? 0 : panSpeed, UInt8(bitPattern: tiltDir), tiltDir == 0 ? 0 : tiltSpeed]
                try transport.controlRequest(
                    request: UVCControlConstants.setCur,
                    selector: UVCControlConstants.ctPanTiltRelativeControl,
                    unitID: UVCControlConstants.cameraTerminalID,
                    data: &payload,
                    isRead: false
                )
                stateLock.lock(); _isMoving = true; stateLock.unlock()
                recordTrial(match: _matchInfo, feature: "follow.nudge", result: String(format: "ok relative pan=%.2f tilt=%.2f", clampedPan, clampedTilt))
            }
            let pulseMs = Int(max(40, min(140, max(abs(clampedPan), abs(clampedTilt)) * 180)))
            try? await Task.sleep(for: .milliseconds(pulseMs))
            // Only send the trailing stop if no newer manual command, cancel, or detach superseded this pulse.
            guard currentGeneration() == generation else { return }
            try? await stopMovement()
            return
        }

        cancelSmoothTimer()
        let plan: (startPan: Int32, startTilt: Int32, targetPan: Int32, targetTilt: Int32, steps: Int) = try await runOnQueue(generation: generation) { [self] in
            let caps = try requireAttachedCapabilities()
            guard caps.supportsAbsolutePanTilt else {
                throw CameraControlError.unsupported("Pan and tilt steering is not available on \(deviceName).")
            }
            if let cur = try? readPanTiltPair(request: UVCControlConstants.getCur) {
                lastPanRaw = cur.pan
                lastTiltRaw = cur.tilt
            }
            let panSpan = Double(Int64(panMaxRaw) - Int64(panMinRaw))
            let tiltSpan = Double(Int64(tiltMaxRaw) - Int64(tiltMinRaw))
            let dPan = quantizedDelta(fraction: clampedPan * 0.08, span: panSpan, resolution: Int64(max(1, panResRaw)))
            let dTilt = quantizedDelta(fraction: clampedTilt * 0.08, span: tiltSpan, resolution: Int64(max(1, tiltResRaw)))
            let targetPan = Int32(max(Int64(panMinRaw), min(Int64(panMaxRaw), Int64(lastPanRaw) + dPan)))
            let targetTilt = Int32(max(Int64(tiltMinRaw), min(Int64(tiltMaxRaw), Int64(lastTiltRaw) + dTilt)))
            let panSteps = Int(abs(Int64(targetPan) - Int64(lastPanRaw)) / Int64(max(1, panResRaw)))
            let tiltSteps = Int(abs(Int64(targetTilt) - Int64(lastTiltRaw)) / Int64(max(1, tiltResRaw)))
            let stepCount = max(1, min(4, max(panSteps, tiltSteps)))
            return (lastPanRaw, lastTiltRaw, targetPan, targetTilt, stepCount)
        }

        for idx in 1...plan.steps {
            guard currentGeneration() == generation else { return }
            let frac = Double(idx) / Double(plan.steps)
            let eased = frac * frac * (3.0 - 2.0 * frac)
            let rawPan = Double(plan.startPan) + Double(Int64(plan.targetPan) - Int64(plan.startPan)) * eased
            let rawTilt = Double(plan.startTilt) + Double(Int64(plan.targetTilt) - Int64(plan.startTilt)) * eased
            try await runOnQueue(generation: generation) { [self] in
                let nextPan = idx == plan.steps ? plan.targetPan : quantizeToResolution(rawPan, min: panMinRaw, max: panMaxRaw, resolution: panResRaw)
                let nextTilt = idx == plan.steps ? plan.targetTilt : quantizeToResolution(rawTilt, min: tiltMinRaw, max: tiltMaxRaw, resolution: tiltResRaw)
                if nextPan != lastPanRaw || nextTilt != lastTiltRaw {
                    try writePanTiltPair(pan: nextPan, tilt: nextTilt)
                    lastPanRaw = nextPan
                    lastTiltRaw = nextTilt
                    smoothPanRaw = Double(nextPan)
                    smoothTiltRaw = Double(nextTilt)
                }
                if idx == plan.steps {
                    recordTrial(match: _matchInfo, feature: "follow.nudge", result: String(format: "ok pan=%.2f tilt=%.2f", clampedPan, clampedTilt))
                }
            }
            if idx < plan.steps {
                try? await Task.sleep(for: .milliseconds(28))
            }
        }
    }

    func setTrackingVelocity(pan: Double, tilt: Double) async throws {
        let generation = currentGeneration()
        let clampedPan = max(-1.0, min(1.0, pan))
        let clampedTilt = max(-1.0, min(1.0, tilt))

        let caps = try requireAttachedCapabilities()
        guard caps.supportsPanTilt else {
            throw CameraControlError.unsupported("Pan and tilt steering is not available on \(deviceName).")
        }

        // Fall back to relative pulse nudge if absolute pan/tilt is unavailable.
        if !caps.supportsAbsolutePanTilt {
            if abs(clampedPan) <= 0.001 && abs(clampedTilt) <= 0.001 {
                try await stopMovement()
            } else {
                try await nudge(panDelta: clampedPan, tiltDelta: clampedTilt)
            }
            return
        }

        try await runOnQueue(generation: generation) { [self] in
            // Normalize tracker step range (maxPanStep ~0.25, maxTiltStep ~0.20) into angular rates.
            // The tracker already shapes the response (proportional + soft saturation), so the
            // mapping stays linear; the jerk-limited profile on the timer does the easing.
            let panNorm = max(-1.0, min(1.0, clampedPan / 0.25))
            let tiltNorm = max(-1.0, min(1.0, clampedTilt / 0.20))

            let maxPanRateRaw = 42.0 * 3600.0   // up to 42°/sec tracking pan
            let maxTiltRateRaw = 30.0 * 3600.0  // up to 30°/sec tracking tilt
            let nextPanRate = abs(clampedPan) <= 0.001 ? 0.0 : panNorm * maxPanRateRaw
            let nextTiltRate = abs(clampedTilt) <= 0.001 ? 0.0 : tiltNorm * maxTiltRateRaw

            let now = CFAbsoluteTimeGetCurrent()
            let needsStart: Bool = stateLock.withLock {
                trackingTargetPanRate = nextPanRate
                trackingTargetTiltRate = nextTiltRate
                trackingLastUpdateTime = now
                return !isTrackingVelocityMode && (abs(nextPanRate) > 1.0 || abs(nextTiltRate) > 1.0)
            }

            if needsStart {
                startSmoothTrackingVelocityTimerLocked(generation: generation)
            }
        }
    }

    private func startSmoothTrackingVelocityTimerLocked(generation: UInt64) {
        let existingTimer: DispatchSourceTimer? = stateLock.withLock {
            let t = smoothTimer
            smoothTimer = nil
            return t
        }
        existingTimer?.cancel()

        if let cur = try? readPanTiltPair(request: UVCControlConstants.getCur) {
            lastPanRaw = cur.pan
            lastTiltRaw = cur.tilt
        }
        smoothPanRaw = Double(lastPanRaw)
        smoothTiltRaw = Double(lastTiltRaw)

        stateLock.withLock {
            _isMoving = true
            isTrackingVelocityMode = true
            trackingPanMotion.reset()
            trackingTiltMotion.reset()
        }

        var lastTickTime = CFAbsoluteTimeGetCurrent()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // ~60 Hz integration so position advances in fine increments between UVC writes.
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let dt = min(0.08, max(0.005, now - lastTickTime))
            lastTickTime = now

            let snapshot: (active: Bool, targetPan: Double, targetTilt: Double, stale: Bool) = self.stateLock.withLock {
                let active = self._attached && self._isMoving && self.isTrackingVelocityMode && self._commandGeneration == generation
                let stale = (now - self.trackingLastUpdateTime) > 0.60
                return (active, self.trackingTargetPanRate, self.trackingTargetTiltRate, stale)
            }
            guard snapshot.active else {
                self.cancelSmoothTimer()
                return
            }

            let desiredPan = snapshot.stale ? 0.0 : snapshot.targetPan
            let desiredTilt = snapshot.stale ? 0.0 : snapshot.targetTilt

            // Jerk-limited S-curve velocity (fluid-head feel): continuous acceleration on
            // ease-in, speed changes, and the final settle. Trapezoidal integration keeps
            // position consistent with the eased velocity.
            let (panVelocity, tiltVelocity, panPrev, tiltPrev, atRest): (Double, Double, Double, Double, Bool) = self.stateLock.withLock {
                let panPrev = self.trackingPanMotion.velocity
                let tiltPrev = self.trackingTiltMotion.velocity
                let pan = self.trackingPanMotion.step(toward: desiredPan, dt: dt, restThreshold: Self.trackingRestThresholdRaw)
                let tilt = self.trackingTiltMotion.step(toward: desiredTilt, dt: dt, restThreshold: Self.trackingRestThresholdRaw)
                let rest = desiredPan == 0 && desiredTilt == 0
                    && self.trackingPanMotion.isAtRest && self.trackingTiltMotion.isAtRest
                return (pan, tilt, panPrev, tiltPrev, rest)
            }

            if atRest {
                self.stateLock.withLock { self._isMoving = false }
                self.cancelSmoothTimer()
                return
            }

            self.smoothPanRaw = max(
                Double(self.panMinRaw),
                min(Double(self.panMaxRaw), self.smoothPanRaw + 0.5 * (panPrev + panVelocity) * dt)
            )
            self.smoothTiltRaw = max(
                Double(self.tiltMinRaw),
                min(Double(self.tiltMaxRaw), self.smoothTiltRaw + 0.5 * (tiltPrev + tiltVelocity) * dt)
            )

            let nextPan = self.quantizeToResolution(self.smoothPanRaw, min: self.panMinRaw, max: self.panMaxRaw, resolution: self.panResRaw)
            let nextTilt = self.quantizeToResolution(self.smoothTiltRaw, min: self.tiltMinRaw, max: self.tiltMaxRaw, resolution: self.tiltResRaw)

            if nextPan != self.lastPanRaw || nextTilt != self.lastTiltRaw {
                do {
                    try self.writePanTiltPair(pan: nextPan, tilt: nextTilt)
                    self.lastPanRaw = nextPan
                    self.lastTiltRaw = nextTilt
                } catch {
                    self.stateLock.withLock { self._isMoving = false }
                    self.cancelSmoothTimer()
                }
            }
        }
        stateLock.withLock { smoothTimer = timer }
        timer.resume()
    }

    func stopMovement() async throws {
        // Stop commands must execute even after cancelling pending move commands.
        let generation = currentGeneration()
        cancelSmoothTimer()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                let isAttached: Bool
                let supportsRel: Bool
                stateLock.lock()
                isAttached = _attached
                supportsRel = _capabilities.supportsRelativePanTilt
                _isMoving = false
                stateLock.unlock()
                guard isAttached else {
                    continuation.resume()
                    return
                }
                if supportsRel {
                    var payload: [UInt8] = [0, 0, 0, 0]
                    do {
                        try transport.controlRequest(
                            request: UVCControlConstants.setCur,
                            selector: UVCControlConstants.ctPanTiltRelativeControl,
                            unitID: UVCControlConstants.cameraTerminalID,
                            data: &payload,
                            isRead: false
                        )
                        // A USB write returning success does not by itself verify physical stopping;
                        // leave `stoppedReliably` nil until observed during the signed-build trial.
                        recordTrial(match: _matchInfo, feature: "move.stop", result: "command accepted (gen=\(generation))", stoppedReliably: nil)
                        continuation.resume()
                    } catch {
                        recordTrial(match: _matchInfo, feature: "move.stop", result: "error: \(error.localizedDescription)", stoppedReliably: false)
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func center() async throws {
        let generation = nextGeneration()
        cancelSmoothTimer()
        try await runOnQueue(generation: generation) { [self] in
            let caps = try requireAttachedCapabilities()
            guard caps.supportsCenter else {
                throw CameraControlError.unsupported("Center is not available on \(deviceName).")
            }
            if caps.supportsRelativePanTilt {
                var stopPayload: [UInt8] = [0, 0, 0, 0]
                try? transport.controlRequest(
                    request: UVCControlConstants.setCur,
                    selector: UVCControlConstants.ctPanTiltRelativeControl,
                    unitID: UVCControlConstants.cameraTerminalID,
                    data: &stopPayload,
                    isRead: false
                )
            }
            try writePanTiltPair(pan: panDefRaw, tilt: tiltDefRaw)
            lastPanRaw = panDefRaw
            lastTiltRaw = tiltDefRaw
            stateLock.lock(); _isMoving = false; stateLock.unlock()
            recordTrial(match: _matchInfo, feature: "center", result: "ok (\(panDefRaw), \(tiltDefRaw))")
        }
    }

    func setZoom(_ value: Double) async throws {
        let generation = currentGeneration()
        try await runOnQueue(generation: generation) { [self] in
            let caps = try requireAttachedCapabilities()
            guard caps.supportsZoom, let range = caps.zoomRange else {
                throw CameraControlError.unsupported("Zoom is not available on \(deviceName).")
            }
            let clamped = min(range.max, max(range.min, value))
            let fraction = (clamped - range.min) / max(0.001, range.max - range.min)
            let span = Double(Int(zoomMaxRaw) - Int(zoomMinRaw))
            let rawStep = Double(max(1, zoomResRaw))
            let raw = UInt16(max(Int(zoomMinRaw), min(Int(zoomMaxRaw), Int(zoomMinRaw) + Int(((fraction * span) / rawStep).rounded() * rawStep))))
            try writeUInt16(raw, selector: UVCControlConstants.ctZoomAbsoluteControl)
            recordTrial(match: _matchInfo, feature: "zoom", result: String(format: "ok %.2f× (raw=%u)", clamped, raw))
        }
    }

    func setBuiltInTracking(enabled: Bool) async throws {
        let caps = capabilities
        guard caps.supportsBuiltInTrackingToggle else {
            throw CameraControlError.unsupported("Camera built-in tracking must be changed in Insta360 Link Controller.")
        }
    }

    func readBuiltInTrackingState() async -> BuiltInTrackingState {
        let caps = capabilities
        return caps.supportsBuiltInTrackingRead ? .inactive : .unchecked
    }

    func trialLog() async -> [CameraHardwareTrialEntry] {
        stateLock.withLock { _trialEntries }
    }

    // MARK: - Helpers

    /// Velocities below ~0.4°/s are treated as rest once a stop has been requested.
    private static let trackingRestThresholdRaw: Double = 0.4 * 3600.0

    /// Fluid-head tuning: gentle ease-in (ω≈5.5 rad/s), slightly firmer landing (ω≈8 rad/s),
    /// and an acceleration cap so large corrections never whip the frame.
    private static func makeTrackingMotion(maxAccelDegrees: Double) -> CinematicAxisMotion {
        CinematicAxisMotion(
            accelerationResponse: 5.5,
            decelerationResponse: 8.0,
            maxAcceleration: maxAccelDegrees * 3600.0
        )
    }

    private func nextGeneration() -> UInt64 {
        stateLock.withLock {
            _commandGeneration &+= 1
            return _commandGeneration
        }
    }

    private func currentGeneration() -> UInt64 {
        stateLock.withLock { _commandGeneration }
    }

    private func requireAttachedCapabilities() throws -> CameraControlCapabilities {
        stateLock.lock()
        let attached = _attached
        let caps = _capabilities
        stateLock.unlock()
        guard attached else { throw CameraControlError.notAttached }
        return caps
    }

    private func runOnQueue<T: Sendable>(generation: UInt64, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard currentGeneration() == generation else {
                    continuation.resume(throwing: CameraControlError.cancelled)
                    return
                }
                do {
                    let result = try work()
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func applyAbsoluteNudgeLocked(panDelta: Double, tiltDelta: Double) throws {
        if let cur = try? readPanTiltPair(request: UVCControlConstants.getCur) {
            lastPanRaw = cur.pan
            lastTiltRaw = cur.tilt
        }
        let panSpan = Double(Int64(panMaxRaw) - Int64(panMinRaw))
        let tiltSpan = Double(Int64(tiltMaxRaw) - Int64(tiltMinRaw))
        // Small bounded step (max 8% of total travel per nudge), aligned to device resolution.
        let dPan = quantizedDelta(fraction: panDelta * 0.08, span: panSpan, resolution: Int64(max(1, panResRaw)))
        let dTilt = quantizedDelta(fraction: tiltDelta * 0.08, span: tiltSpan, resolution: Int64(max(1, tiltResRaw)))
        let nextPan = Int32(max(Int64(panMinRaw), min(Int64(panMaxRaw), Int64(lastPanRaw) + dPan)))
        let nextTilt = Int32(max(Int64(tiltMinRaw), min(Int64(tiltMaxRaw), Int64(lastTiltRaw) + dTilt)))
        try writePanTiltPair(pan: nextPan, tilt: nextTilt)
        lastPanRaw = nextPan
        lastTiltRaw = nextTilt
    }

    private func cancelSmoothTimer() {
        let timer: DispatchSourceTimer? = stateLock.withLock {
            let t = smoothTimer
            smoothTimer = nil
            isTrackingVelocityMode = false
            trackingPanMotion.reset()
            trackingTiltMotion.reset()
            trackingTargetPanRate = 0
            trackingTargetTiltRate = 0
            return t
        }
        timer?.cancel()
    }

    private func startSmoothAbsoluteMoveLocked(direction: CameraMoveDirection, speed: Double, generation: UInt64) throws {
        cancelSmoothTimer()
        if let cur = try? readPanTiltPair(request: UVCControlConstants.getCur) {
            lastPanRaw = cur.pan
            lastTiltRaw = cur.tilt
        }
        smoothPanRaw = Double(lastPanRaw)
        smoothTiltRaw = Double(lastTiltRaw)

        let panDir: Double = direction == .left ? -1 : direction == .right ? 1 : 0
        let tiltDir: Double = direction == .down ? -1 : direction == .up ? 1 : 0

        // Immediate gentle 1-step response so quick taps nudge smoothly by 1 degree.
        let initialPan = quantizeToResolution(
            smoothPanRaw + panDir * Double(max(1, panResRaw)),
            min: panMinRaw,
            max: panMaxRaw,
            resolution: panResRaw
        )
        let initialTilt = quantizeToResolution(
            smoothTiltRaw + tiltDir * Double(max(1, tiltResRaw)),
            min: tiltMinRaw,
            max: tiltMaxRaw,
            resolution: tiltResRaw
        )
        if initialPan != lastPanRaw || initialTilt != lastTiltRaw {
            try writePanTiltPair(pan: initialPan, tilt: initialTilt)
            lastPanRaw = initialPan
            lastTiltRaw = initialTilt
            smoothPanRaw = Double(initialPan)
            smoothTiltRaw = Double(initialTilt)
        }

        stateLock.withLock { _isMoving = true }

        // Smooth ease-in velocity curve (~17°/s -> ~48°/s pan, ~13°/s -> ~36°/s tilt at speed 0.6)
        // streamed at ~33 Hz so the gimbal motor stays in continuous glide without stop-start stutter.
        let speedScale = speed / 0.6
        let maxPanRateRaw = 48.0 * 3600.0 * speedScale
        let maxTiltRateRaw = 36.0 * 3600.0 * speedScale
        let rampDuration = 0.28
        let startTime = CFAbsoluteTimeGetCurrent()
        var lastTickTime = startTime

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(30), repeating: .milliseconds(30), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let stillActive: Bool = self.stateLock.withLock {
                self._attached && self._isMoving && self._commandGeneration == generation
            }
            guard stillActive else {
                self.cancelSmoothTimer()
                return
            }

            let now = CFAbsoluteTimeGetCurrent()
            let dt = min(0.08, max(0.005, now - lastTickTime))
            lastTickTime = now

            let u = min(1.0, max(0.0, (now - startTime) / rampDuration))
            let eased = u * u * (3.0 - 2.0 * u)
            let rateFactor = 0.35 + 0.65 * eased

            if panDir != 0 {
                self.smoothPanRaw = max(
                    Double(self.panMinRaw),
                    min(Double(self.panMaxRaw), self.smoothPanRaw + panDir * maxPanRateRaw * rateFactor * dt)
                )
            }
            if tiltDir != 0 {
                self.smoothTiltRaw = max(
                    Double(self.tiltMinRaw),
                    min(Double(self.tiltMaxRaw), self.smoothTiltRaw + tiltDir * maxTiltRateRaw * rateFactor * dt)
                )
            }

            let nextPan = self.quantizeToResolution(self.smoothPanRaw, min: self.panMinRaw, max: self.panMaxRaw, resolution: self.panResRaw)
            let nextTilt = self.quantizeToResolution(self.smoothTiltRaw, min: self.tiltMinRaw, max: self.tiltMaxRaw, resolution: self.tiltResRaw)

            if nextPan != self.lastPanRaw || nextTilt != self.lastTiltRaw {
                do {
                    try self.writePanTiltPair(pan: nextPan, tilt: nextTilt)
                    self.lastPanRaw = nextPan
                    self.lastTiltRaw = nextTilt
                } catch {
                    self.stateLock.withLock { self._isMoving = false }
                    self.cancelSmoothTimer()
                    return
                }
            }

            let hitPanLimit = (panDir < 0 && nextPan <= self.panMinRaw) || (panDir > 0 && nextPan >= self.panMaxRaw)
            let hitTiltLimit = (tiltDir < 0 && nextTilt <= self.tiltMinRaw) || (tiltDir > 0 && nextTilt >= self.tiltMaxRaw)
            if hitPanLimit || hitTiltLimit {
                self.stateLock.withLock { self._isMoving = false }
                self.cancelSmoothTimer()
            }
        }
        stateLock.withLock { smoothTimer = timer }
        timer.resume()
    }

    private func quantizeToResolution(_ value: Double, min minVal: Int32, max maxVal: Int32, resolution: Int32) -> Int32 {
        let res = Double(max(1, resolution))
        let snapped = Int64((value / res).rounded()) * Int64(max(1, resolution))
        return Int32(max(Int64(minVal), min(Int64(maxVal), snapped)))
    }

    private func quantizedDelta(fraction: Double, span: Double, resolution: Int64) -> Int64 {
        guard abs(fraction) > 0.0001 else { return 0 }
        let raw = fraction * span
        let steps = Int64((raw / Double(resolution)).rounded())
        if steps == 0 {
            return fraction > 0 ? resolution : -resolution
        }
        return steps * resolution
    }

    private func queryControlInfo(selector: UInt8) throws -> UInt8 {
        var bytes: [UInt8] = [0]
        try transport.controlRequest(
            request: UVCControlConstants.getInfo,
            selector: selector,
            unitID: UVCControlConstants.cameraTerminalID,
            data: &bytes,
            isRead: true
        )
        return bytes[0]
    }

    private func readUInt16(request: UInt8, selector: UInt8) throws -> UInt16 {
        var bytes: [UInt8] = [0, 0]
        try transport.controlRequest(
            request: request,
            selector: selector,
            unitID: UVCControlConstants.cameraTerminalID,
            data: &bytes,
            isRead: true
        )
        return UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
    }

    private func writeUInt16(_ value: UInt16, selector: UInt8) throws {
        var bytes: [UInt8] = [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
        try transport.controlRequest(
            request: UVCControlConstants.setCur,
            selector: selector,
            unitID: UVCControlConstants.cameraTerminalID,
            data: &bytes,
            isRead: false
        )
    }

    private func readPanTiltPair(request: UInt8) throws -> (pan: Int32, tilt: Int32) {
        var bytes = [UInt8](repeating: 0, count: 8)
        try transport.controlRequest(
            request: request,
            selector: UVCControlConstants.ctPanTiltAbsoluteControl,
            unitID: UVCControlConstants.cameraTerminalID,
            data: &bytes,
            isRead: true
        )
        let pan = Int32(bitPattern: UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24))
        let tilt = Int32(bitPattern: UInt32(bytes[4]) | (UInt32(bytes[5]) << 8) | (UInt32(bytes[6]) << 16) | (UInt32(bytes[7]) << 24))
        return (pan, tilt)
    }

    private func writePanTiltPair(pan: Int32, tilt: Int32) throws {
        let p = UInt32(bitPattern: pan)
        let t = UInt32(bitPattern: tilt)
        var bytes: [UInt8] = [
            UInt8(p & 0xFF), UInt8((p >> 8) & 0xFF), UInt8((p >> 16) & 0xFF), UInt8((p >> 24) & 0xFF),
            UInt8(t & 0xFF), UInt8((t >> 8) & 0xFF), UInt8((t >> 16) & 0xFF), UInt8((t >> 24) & 0xFF)
        ]
        try transport.controlRequest(
            request: UVCControlConstants.setCur,
            selector: UVCControlConstants.ctPanTiltAbsoluteControl,
            unitID: UVCControlConstants.cameraTerminalID,
            data: &bytes,
            isRead: false
        )
    }

    private func recordTrial(match: UVCMatchInfo?, feature: String, result: String, stoppedReliably: Bool? = nil) {
        let (formatLabel, isRecording) = stateLock.withLock { (_activeFormatLabel, _recordingActive) }
        let entry = CameraHardwareTrialEntry(
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            deviceName: deviceName,
            deviceModel: modelID ?? match?.productName ?? "",
            usbLocationID: match.map { String(format: "0x%08x", $0.locationID) } ?? "unknown",
            vendorID: match.map { String(format: "0x%04x", $0.vendorID) } ?? "unknown",
            productID: match.map { String(format: "0x%04x", $0.productID) } ?? "unknown",
            firmwareVersion: match?.firmwareVersion ?? "unknown",
            format: formatLabel,
            feature: feature,
            commandResult: result,
            visibleMovement: nil,
            stoppedReliably: stoppedReliably,
            linkControllerRunning: linkControllerDetector(),
            recordingActive: isRecording
        )
        stateLock.withLock {
            _trialEntries.append(entry)
            if _trialEntries.count > 200 { _trialEntries.removeFirst(_trialEntries.count - 200) }
        }
    }

    static func isLinkControllerRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            let bundle = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            return bundle.contains("insta360") || name.contains("link controller")
        }
    }
}
