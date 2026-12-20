import Foundation
import SwiftData
import UniformTypeIdentifiers
import VideoEditorCore

/// Audio recording & export container/codec format.
nonisolated enum AudioRecordingFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case wav
    case alac
    case flac
    case aiff
    case m4a
    case caf

    var id: String { rawValue }

    var isLossless: Bool {
        switch self {
        case .wav, .alac, .flac, .aiff, .caf: true
        case .m4a: false
        }
    }

    var fileExtension: String {
        switch self {
        case .wav: "wav"
        case .alac: "m4a"
        case .flac: "flac"
        case .aiff: "aiff"
        case .m4a: "m4a"
        case .caf: "caf"
        }
    }

    var displayName: String {
        switch self {
        case .wav: "WAV (Lossless PCM)"
        case .alac: "ALAC (Apple Lossless)"
        case .flac: "FLAC (Lossless)"
        case .aiff: "AIFF (Lossless PCM)"
        case .m4a: "M4A (AAC)"
        case .caf: "CAF (Lossless PCM)"
        }
    }

    var shortLabel: String {
        switch self {
        case .wav: "WAV"
        case .alac: "ALAC"
        case .flac: "FLAC"
        case .aiff: "AIFF"
        case .m4a: "M4A"
        case .caf: "CAF"
        }
    }

    var utType: UTType {
        switch self {
        case .wav: .wav
        case .alac, .m4a: .mpeg4Audio
        case .flac: UTType(filenameExtension: "flac") ?? .audio
        case .aiff: .aiff
        case .caf: UTType(filenameExtension: "caf") ?? .audio
        }
    }

    /// Formats offered directly in the audio recorder window.
    static let recordableCases: [AudioRecordingFormat] = [.wav, .alac, .flac, .aiff, .m4a]

    /// All formats offered in the footage right-click export menu.
    static let exportableCases: [AudioRecordingFormat] = [.wav, .alac, .flac, .aiff, .m4a, .caf]
}

/// Quality tier controlling sample rate, PCM bit depth, and AAC bitrate.
nonisolated enum AudioRecordingQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard
    case high
    case studio
    case mastering

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standard: "Standard"
        case .high: "High"
        case .studio: "Studio"
        case .mastering: "Mastering"
        }
    }

    var sampleRate: Int {
        switch self {
        case .standard: 44_100
        case .high: 48_000
        case .studio: 48_000
        case .mastering: 96_000
        }
    }

    var pcmBitDepth: Int {
        switch self {
        case .standard: 16
        case .high: 16
        case .studio: 24
        case .mastering: 24
        }
    }

    var aacBitRate: Int {
        switch self {
        case .standard: 128_000
        case .high: 256_000
        case .studio: 320_000
        case .mastering: 320_000
        }
    }

    func detailLabel(for format: AudioRecordingFormat) -> String {
        let rateKHz: String = sampleRate % 1000 == 0
            ? "\(sampleRate / 1000) kHz"
            : String(format: "%.1f kHz", Double(sampleRate) / 1000.0)
        if format.isLossless {
            return "\(rateKHz) · \(pcmBitDepth)-bit"
        } else {
            return "\(rateKHz) · \(aacBitRate / 1000) kbps"
        }
    }
}

nonisolated enum AudioRecordingChannelMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case stereo
    case mono

    var id: String { rawValue }

    var channelCount: Int {
        switch self {
        case .stereo: 2
        case .mono: 1
        }
    }

    var displayName: String {
        switch self {
        case .stereo: "Stereo"
        case .mono: "Mono"
        }
    }
}

nonisolated enum AudioRecordingSystemAudioMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case allApps
    case selectedApps

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: "Off"
        case .allApps: "All Laptop Audio"
        case .selectedApps: "Selected Apps"
        }
    }
}

nonisolated enum AudioDenoisePreset: String, CaseIterable, Identifiable, Sendable {
    case light
    case balanced
    case strong

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .light: "Light"
        case .balanced: "Balanced"
        case .strong: "Strong"
        }
    }

    var strength: Double {
        switch self {
        case .light: 0.35
        case .balanced: 0.65
        case .strong: 0.90
        }
    }
}

nonisolated struct AudioRecordingSettings: Codable, Hashable, Sendable {
    var microphoneIDs: [String] = []
    var systemAudioMode: AudioRecordingSystemAudioMode = .off
    var applicationBundleIDs: [String] = []
    var format: AudioRecordingFormat = .wav
    var quality: AudioRecordingQuality = .high
    var channelMode: AudioRecordingChannelMode = .stereo
    var denoiseStrength: Double = AudioDenoisePreset.balanced.strength

    var includeLaptopAudio: Bool {
        get { systemAudioMode != .off }
        set {
            if newValue {
                if systemAudioMode == .off { systemAudioMode = .allApps }
            } else {
                systemAudioMode = .off
            }
        }
    }

    var hasAnyInput: Bool {
        !microphoneIDs.isEmpty || systemAudioMode != .off
    }

    private enum CodingKeys: String, CodingKey {
        case microphoneIDs, systemAudioMode, applicationBundleIDs
        case format, quality, channelMode, denoiseStrength
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        microphoneIDs = try c.decodeIfPresent([String].self, forKey: .microphoneIDs) ?? []
        systemAudioMode = try c.decodeIfPresent(AudioRecordingSystemAudioMode.self, forKey: .systemAudioMode) ?? .off
        applicationBundleIDs = try c.decodeIfPresent([String].self, forKey: .applicationBundleIDs) ?? []
        format = try c.decodeIfPresent(AudioRecordingFormat.self, forKey: .format) ?? .wav
        quality = try c.decodeIfPresent(AudioRecordingQuality.self, forKey: .quality) ?? .high
        channelMode = try c.decodeIfPresent(AudioRecordingChannelMode.self, forKey: .channelMode) ?? .stereo
        denoiseStrength = try c.decodeIfPresent(Double.self, forKey: .denoiseStrength) ?? AudioDenoisePreset.balanced.strength
    }
}

@Model
final class AudioRecordingProject: GroupableProject {
    var id: UUID = UUID()
    var name: String
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var groupID: UUID?
    var settingsData: Data = Data()

    @Relationship(deleteRule: .cascade, inverse: \AudioRecordingTake.project)
    var takes: [AudioRecordingTake] = []

    var visibleTakes: [AudioRecordingTake] {
        takes.filter { !$0.isRemovedFromLibrary }
    }

    init(name: String) {
        self.name = name
    }

    var settings: AudioRecordingSettings {
        get { (try? JSONDecoder().decode(AudioRecordingSettings.self, from: settingsData)) ?? AudioRecordingSettings() }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                settingsData = data
                updatedAt = Date()
            }
        }
    }
}

@Model
final class AudioRecordingTake {
    var id: UUID = UUID()
    var createdAt: Date = Date()
    var name: String
    var durationSeconds: Double = 0
    /// Currently active audio path (either `originalAudioFilePath` or `denoisedAudioFilePath`).
    var audioFilePath: String
    var originalAudioFilePath: String
    var denoisedAudioFilePath: String?
    var isDenoiseApplied: Bool = false
    var denoiseStrength: Double = AudioDenoisePreset.balanced.strength
    var formatRawValue: String = AudioRecordingFormat.wav.rawValue
    var qualityRawValue: String = AudioRecordingQuality.high.rawValue
    var sampleRate: Int = 48_000
    var bitDepth: Int = 16
    var channelCount: Int = 2
    var inputSummary: String = ""
    var isRemovedFromLibrary: Bool = false
    var project: AudioRecordingProject?

    init(
        name: String,
        audioFilePath: String,
        durationSeconds: Double,
        format: AudioRecordingFormat,
        quality: AudioRecordingQuality,
        channelMode: AudioRecordingChannelMode,
        inputSummary: String,
        project: AudioRecordingProject? = nil
    ) {
        self.name = name
        self.audioFilePath = audioFilePath
        self.originalAudioFilePath = audioFilePath
        self.durationSeconds = durationSeconds
        self.formatRawValue = format.rawValue
        self.qualityRawValue = quality.rawValue
        self.sampleRate = quality.sampleRate
        self.bitDepth = quality.pcmBitDepth
        self.channelCount = channelMode.channelCount
        self.inputSummary = inputSummary
        self.project = project
    }

    var formatEnum: AudioRecordingFormat {
        AudioRecordingFormat(rawValue: formatRawValue) ?? .wav
    }

    var qualityEnum: AudioRecordingQuality {
        AudioRecordingQuality(rawValue: qualityRawValue) ?? .high
    }

    var channelModeEnum: AudioRecordingChannelMode {
        channelCount <= 1 ? .mono : .stereo
    }

    var audioURL: URL {
        ProjectStorage.for(model: self).absoluteURL(for: audioFilePath)
    }

    var originalAudioURL: URL {
        ProjectStorage.for(model: self).absoluteURL(for: originalAudioFilePath)
    }

    var denoisedAudioURL: URL? {
        denoisedAudioFilePath.map { ProjectStorage.for(model: self).absoluteURL(for: $0) }
    }

    var formatSummary: String {
        let rateKHz = sampleRate % 1000 == 0
            ? "\(sampleRate / 1000) kHz"
            : String(format: "%.1f kHz", Double(sampleRate) / 1000.0)
        var parts = [formatEnum.shortLabel]
        if formatEnum.isLossless {
            parts.append("Lossless")
            parts.append("\(rateKHz)/\(bitDepth)-bit")
        } else {
            parts.append(rateKHz)
        }
        if isDenoiseApplied {
            parts.append("Denoised")
        }
        return parts.joined(separator: " · ")
    }
}
