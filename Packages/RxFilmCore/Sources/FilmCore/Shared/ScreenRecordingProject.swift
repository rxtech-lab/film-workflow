import CoreGraphics
import Foundation
import SwiftData
import VideoEditorCore

nonisolated enum ScreenRecordingMode: String, Codable, CaseIterable, Sendable { case content, actions }
nonisolated enum RecordingSourceKind: String, Codable, CaseIterable, Sendable { case display, window, area, device, webcam }
nonisolated enum RecordingAudioMode: String, Codable, CaseIterable, Sendable { case off, selectedApps, allApps }

nonisolated struct CameraCaptureFormat: Codable, Hashable, Identifiable, Sendable {
    var width: Int
    var height: Int
    var fps: Int
    /// Optional exact fractional frame rate applied by the capture device
    /// (e.g. `29.97003`, `30.00003`, `60.00024`), stored separately from the
    /// integer preset `fps` for picker compatibility and Codable backward compatibility.
    var exactFPS: Double?

    init(width: Int, height: Int, fps: Int, exactFPS: Double? = nil) {
        self.width = width
        self.height = height
        self.fps = fps
        self.exactFPS = exactFPS
    }

    var id: String { "\(width)x\(height)@\(fps)" }

    /// The effective frame rate in frames per second, preserving fractional UVC/NTSC rates.
    var effectiveFPS: Double {
        if let exactFPS, exactFPS.isFinite, exactFPS > 0 {
            return exactFPS
        }
        return Double(max(1, fps))
    }

    var nominalFrameDurationSeconds: Double {
        1.0 / effectiveFPS
    }

    var displayLabel: String {
        "\(width) × \(height) · \(Self.formatFPSLabel(effectiveFPS))"
    }

    var pixelCount: Int { width * height }
    var aspectRatio: Double { Double(width) / Double(max(1, height)) }

    func matchesPreset(_ other: CameraCaptureFormat) -> Bool {
        width == other.width && height == other.height && fps == other.fps
    }

    /// Default frame-rate cadence tolerance (in fps) strict enough to reject
    /// NTSC/integer mismatches (e.g. 29.97 vs 30.0, 59.94 vs 60.0) while tolerating
    /// minor UVC/CMTime rounding jitter (e.g. 30.00003 vs 30.0).
    static let strictCadenceFPSTolerance: Double = 0.005

    func matchesCadence(_ other: CameraCaptureFormat, tolerance: Double = CameraCaptureFormat.strictCadenceFPSTolerance) -> Bool {
        width == other.width && height == other.height && Self.cadenceMatches(effectiveFPS, expectedFPS: other.effectiveFPS, tolerance: tolerance)
    }

    static func cadenceMatches(_ actualFPS: Double, expectedFPS: Double, tolerance: Double = strictCadenceFPSTolerance) -> Bool {
        guard actualFPS.isFinite, actualFPS > 0, expectedFPS.isFinite, expectedFPS > 0 else { return false }
        return abs(actualFPS - expectedFPS) <= tolerance
    }

    static func frameDurationMatches(_ actualDuration: Double, expectedDuration: Double, fpsTolerance: Double = strictCadenceFPSTolerance) -> Bool {
        guard actualDuration.isFinite, actualDuration > 0, expectedDuration.isFinite, expectedDuration > 0 else { return false }
        return cadenceMatches(1.0 / actualDuration, expectedFPS: 1.0 / expectedDuration, tolerance: fpsTolerance)
    }

    static func formatFPSLabel(_ rate: Double) -> String {
        let safeRate = (rate.isFinite && rate > 0) ? rate : 30.0
        let rounded = safeRate.rounded()
        if abs(safeRate - rounded) >= 0.005 {
            return String(format: "%.2f fps", safeRate)
        }
        return "\(max(1, Int(rounded))) fps"
    }

    static func closest(to requested: CameraCaptureFormat?, in supported: [CameraCaptureFormat]) -> (selected: CameraCaptureFormat?, changed: Bool) {
        guard !supported.isEmpty else { return (nil, false) }
        guard let requested else {
            let preferred = supported.first { $0.width == 1920 && $0.height == 1080 && $0.fps == 30 }
                ?? supported.first { $0.width == 1920 && $0.height == 1080 }
                ?? supported.min { abs($0.pixelCount - 1920 * 1080) < abs($1.pixelCount - 1920 * 1080) }
                ?? supported.first
            return (preferred, false)
        }
        if let exact = supported.first(where: { $0.matchesPreset(requested) }) {
            return (exact, false)
        }
        let best = supported.min { lhs, rhs in
            let lhsFPSPenalty = lhs.fps == requested.fps ? 0 : 1
            let rhsFPSPenalty = rhs.fps == requested.fps ? 0 : 1
            if lhsFPSPenalty != rhsFPSPenalty { return lhsFPSPenalty < rhsFPSPenalty }
            let lhsPixels = abs(lhs.pixelCount - requested.pixelCount)
            let rhsPixels = abs(rhs.pixelCount - requested.pixelCount)
            if lhsPixels != rhsPixels { return lhsPixels < rhsPixels }
            let lhsRatio = abs(lhs.aspectRatio - requested.aspectRatio)
            let rhsRatio = abs(rhs.aspectRatio - requested.aspectRatio)
            if abs(lhsRatio - rhsRatio) > 0.001 { return lhsRatio < rhsRatio }
            return lhs.fps > rhs.fps
        }
        let changed = best.map { !$0.matchesPreset(requested) } ?? true
        return (best, changed)
    }
}

nonisolated struct RecordingSettings: Codable, Hashable, Sendable {
    var mode: ScreenRecordingMode = .content
    var sourceKind: RecordingSourceKind = .display
    var sourceID: String = ""
    // Optional storage keeps settings written before multi-window capture readable.
    private var windowSelection: [String]?
    var selectedWindowIDs: [String] {
        get { windowSelection ?? (sourceKind == .window && !sourceID.isEmpty ? [sourceID] : []) }
        set {
            var seen = Set<String>()
            windowSelection = newValue.filter { !$0.isEmpty && seen.insert($0).inserted }
            if sourceKind == .window { sourceID = windowSelection?.first ?? "" }
        }
    }
    var captureSourceIDs: [String] {
        switch sourceKind {
        case .window: selectedWindowIDs
        case .webcam: effectiveWebcamCameraID.isEmpty ? [] : [effectiveWebcamCameraID]
        default: [sourceID]
        }
    }
    var area: CGRect = .zero
    var cameraIDs: [String] = []
    var microphoneIDs: [String] = []
    var audioMode: RecordingAudioMode = .off
    var applicationBundleIDs: [String] = []
    var fps: Int = 60
    var cameraFPS: Int = 30
    var countdown: Int = 3
    var showPet: Bool = true
    var deviceAutomationURL: String = "http://127.0.0.1:4723"
    var deviceUDID: String = ""
    var deviceAppBundleID: String = ""

    // Webcam mode selections & requested format (optional for backward-compatible decoding).
    var webcamCameraID: String?
    var webcamCameraName: String?
    var webcamMicrophoneID: String?
    var webcamMicrophoneName: String?
    var webcamFormat: CameraCaptureFormat?
    var previewMirrored: Bool = false

    var isWebcam: Bool { sourceKind == .webcam }

    var effectiveWebcamCameraID: String {
        if let id = webcamCameraID, !id.isEmpty { return id }
        return cameraIDs.first ?? ""
    }

    var effectiveWebcamMicrophoneID: String? {
        guard let id = webcamMicrophoneID, !id.isEmpty else { return nil }
        return id
    }

    mutating func setWebcamCamera(id: String, name: String?) {
        webcamCameraID = id.isEmpty ? nil : id
        webcamCameraName = id.isEmpty ? nil : (name ?? webcamCameraName)
        if sourceKind == .webcam {
            cameraIDs = id.isEmpty ? [] : [id]
        }
    }

    mutating func setWebcamMicrophone(id: String?, name: String?) {
        let normalized = (id?.isEmpty == false) ? id : nil
        webcamMicrophoneID = normalized
        webcamMicrophoneName = normalized == nil ? nil : (name ?? webcamMicrophoneName)
        if sourceKind == .webcam {
            microphoneIDs = normalized.map { [$0] } ?? []
        }
    }

    private enum CodingKeys: String, CodingKey {
        case mode, sourceKind, sourceID, windowSelection = "selectedWindowIDs", area
        case cameraIDs, microphoneIDs, audioMode, applicationBundleIDs, fps, cameraFPS, countdown, showPet
        case deviceAutomationURL, deviceUDID, deviceAppBundleID
        case webcamCameraID, webcamCameraName, webcamMicrophoneID, webcamMicrophoneName, webcamFormat, previewMirrored
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(ScreenRecordingMode.self, forKey: .mode) ?? .content
        sourceKind = try c.decodeIfPresent(RecordingSourceKind.self, forKey: .sourceKind) ?? .display
        sourceID = try c.decodeIfPresent(String.self, forKey: .sourceID) ?? ""
        windowSelection = try c.decodeIfPresent([String].self, forKey: .windowSelection)
        area = try c.decodeIfPresent(CGRect.self, forKey: .area) ?? .zero
        cameraIDs = try c.decodeIfPresent([String].self, forKey: .cameraIDs) ?? []
        microphoneIDs = try c.decodeIfPresent([String].self, forKey: .microphoneIDs) ?? []
        audioMode = try c.decodeIfPresent(RecordingAudioMode.self, forKey: .audioMode) ?? .off
        applicationBundleIDs = try c.decodeIfPresent([String].self, forKey: .applicationBundleIDs) ?? []
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        cameraFPS = try c.decodeIfPresent(Int.self, forKey: .cameraFPS) ?? 30
        countdown = try c.decodeIfPresent(Int.self, forKey: .countdown) ?? 3
        showPet = try c.decodeIfPresent(Bool.self, forKey: .showPet) ?? true
        deviceAutomationURL = try c.decodeIfPresent(String.self, forKey: .deviceAutomationURL) ?? "http://127.0.0.1:4723"
        deviceUDID = try c.decodeIfPresent(String.self, forKey: .deviceUDID) ?? ""
        deviceAppBundleID = try c.decodeIfPresent(String.self, forKey: .deviceAppBundleID) ?? ""
        webcamCameraID = try c.decodeIfPresent(String.self, forKey: .webcamCameraID)
        webcamCameraName = try c.decodeIfPresent(String.self, forKey: .webcamCameraName)
        webcamMicrophoneID = try c.decodeIfPresent(String.self, forKey: .webcamMicrophoneID)
        webcamMicrophoneName = try c.decodeIfPresent(String.self, forKey: .webcamMicrophoneName)
        webcamFormat = try c.decodeIfPresent(CameraCaptureFormat.self, forKey: .webcamFormat)
        previewMirrored = try c.decodeIfPresent(Bool.self, forKey: .previewMirrored) ?? false
    }
}

nonisolated enum RecordingEasing: String, Codable, CaseIterable, Sendable {
    case linear, easeIn, easeOut, easeInOut
    func evaluate(_ value: Double) -> Double { let t = min(1, max(0, value)); switch self { case .linear: return t; case .easeIn: return t * t; case .easeOut: return 1 - (1 - t) * (1 - t); case .easeInOut: return t * t * (3 - 2 * t) } }
}
nonisolated struct RecordingAction: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case move, click, drag, scroll, key, text, focus, positionWindow, wait, waitForWindow, waitForElement
        case startCapture, pauseCapture, resumeCapture, changeSource, changeInputs, screenshot, secureInput
        case deviceTap, deviceSwipe, deviceText
    }
    var id = UUID()
    var kind: Kind
    var time: Double = 0
    var duration: Double = 0.3
    var enabled = true
    var x: Double = 0.5
    var y: Double = 0.5
    var endX: Double = 0.5
    var endY: Double = 0.5
    var deltaX: Double = 0
    var deltaY: Double = 0
    var button: Int = 0
    var keyCode: Int = 0
    var modifiers: UInt64 = 0
    var text: String = ""
    var bundleID: String = ""
    var windowTitle: String = ""
    var windowID: UInt32?
    var accessibilityIdentifier: String?
    var settings: RecordingSettings?
    var referenceImagePath: String?
    var actualTime: Double?
    var easing: RecordingEasing?
}

nonisolated struct RecordingGeometryEvent: Codable, Hashable, Sendable {
    var time: Double
    var frame: CGRect
    var orientationDegrees: Double = 0
}
nonisolated struct RecordingComponent: Codable, Identifiable, Hashable, Sendable {
    enum Role: String, Codable, Sendable { case screen, camera, microphone, applicationAudio, systemAudio, deviceAudio, cursor, shortcuts }
    var id = UUID()
    var role: Role
    var name: String
    var filePath: String
    var start: Double = 0
    var duration: Double = 0
    var width: Int = 0
    var height: Int = 0
    var fps: Double?
    var captureFormat: CameraCaptureFormat?
    var sourceID: String = ""
    var cues: [TextCue] = []
    var presentation: RecordingClipPresentation?
    var sourceIdentity: RecordingSource?
    var geometry: [RecordingGeometryEvent]?
    var sourceKind: SourceKind {
        switch role {
        case .screen, .camera: .video
        case .cursor: .image
        case .shortcuts: .captions
        default: .audio
        }
    }
}

@Model final class ScreenRecordingProject: GroupableProject {
    var id: UUID = UUID()
    var name: String
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var groupID: UUID?
    var settingsData: Data = Data()
    var actionsData: Data = Data()
    var presentationData: Data = Data()
    var shortcutStyleData: Data = Data()
    @Relationship(deleteRule: .cascade, inverse: \RecordingTake.project) var takes: [RecordingTake] = []
    var visibleTakes: [RecordingTake] { takes.filter { !$0.isRemovedFromLibrary } }
    init(name: String) { self.name = name }
    var settings: RecordingSettings {
        get { (try? JSONDecoder().decode(RecordingSettings.self, from: settingsData)) ?? RecordingSettings() }
        set { if let data = try? JSONEncoder().encode(newValue) { settingsData = data; updatedAt = Date() } }
    }
    var actions: [RecordingAction] {
        get { (try? JSONDecoder().decode([RecordingAction].self, from: actionsData)) ?? [] }
        set { if let data = try? JSONEncoder().encode(newValue) { actionsData = data; updatedAt = Date() } }
    }
    var presentation: RecordingClipPresentation {
        get { (try? JSONDecoder().decode(RecordingClipPresentation.self, from: presentationData)) ?? .init() }
        set { if let data = try? JSONEncoder().encode(newValue) { presentationData = data; updatedAt = Date() } }
    }
    var shortcutStyle: TextStyle {
        get { (try? JSONDecoder().decode(TextStyle.self, from: shortcutStyleData)) ?? .caption }
        set { if let data = try? JSONEncoder().encode(newValue) { shortcutStyleData = data; updatedAt = Date() } }
    }
}

@Model final class RecordingTake {
    var id: UUID = UUID()
    var formatVersion: Int = 1
    var operationID: UUID?
    var createdAt: Date = Date()
    var name: String
    var duration: Double = 0
    var componentsData: Data = Data()
    var actionsData: Data = Data()
    var isInterrupted: Bool = false
    // Timeline sources continue resolving removed takes and their components.
    var isRemovedFromLibrary: Bool = false
    var project: ScreenRecordingProject?
    init(name: String) { self.name = name }
    var components: [RecordingComponent] {
        get { (try? JSONDecoder().decode([RecordingComponent].self, from: componentsData)) ?? [] }
        set { if let data = try? JSONEncoder().encode(newValue) { componentsData = data } }
    }
    var primary: RecordingComponent? { components.first { $0.role == .screen } ?? components.first { $0.role == .camera } }
    var isWebcamTake: Bool { !components.contains { $0.role == .screen } && components.contains { $0.role == .camera } }
    var microphoneComponent: RecordingComponent? { components.first { $0.role == .microphone } }
    var formatSummary: String? {
        guard let primary, primary.width > 0, primary.height > 0 else { return nil }
        if let captureFormat = primary.captureFormat { return captureFormat.displayLabel }
        if let fps = primary.fps, fps > 0 { return "\(primary.width) × \(primary.height) · \(CameraCaptureFormat.formatFPSLabel(fps))" }
        return "\(primary.width) × \(primary.height)"
    }
}

extension RecordingTake: TimelineDurationChangeable, TimelineCuttable, LibPreviewableProtocol {
    var clipSource: ClipSource { .init(id: "screenRecording:\(id)", kind: .video, displayName: name) }
    var mediaURL: URL? { primary.map { ProjectStorage.for(model: self).absoluteURL(for: $0.filePath) } }
    var storedDuration: Double? { duration }
    var naturalSize: CGSize? { primary.map { CGSize(width: $0.width, height: $0.height) } }
}

nonisolated struct RecordingSource: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var name: String
    var kind: String
    var bundleID: String = ""
    var windowID: UInt32?
    var frame: CGRect = .zero
    var deviceTypeLabel: String?
    var isVirtualCamera: Bool?
    var modelID: String?
    var manufacturer: String?
    var transportType: Int32?
    var supportedFormats: [CameraCaptureFormat]?
}
