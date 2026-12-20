import AVFoundation
import Foundation
import SwiftData
import Testing
import VideoEditorCore
@testable import film_workflow

@Suite("Audio recording, multi-input mixdown, denoise & format export", .serialized)
struct AudioRecordingTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecordingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeSineWAV(
        to url: URL,
        frequency: Double,
        amplitude: Float,
        durationSeconds: Double,
        sampleRate: Double = 48_000,
        channels: Int = 2
    ) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            throw AudioExportError.encoderSetupFailed("Could not build test format")
        }
        let frameCount = AVAudioFrameCount((durationSeconds * sampleRate).rounded())
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channelData = buffer.floatChannelData else {
            throw AudioExportError.encoderSetupFailed("Could not allocate test buffer")
        }
        buffer.frameLength = frameCount
        for i in 0..<Int(frameCount) {
            let sample = Float(sin(2.0 * .pi * frequency * Double(i) / sampleRate)) * amplitude
            for c in 0..<channels {
                channelData[c][i] = sample
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    @Test("Settings persist multiple microphones, laptop audio, lossless format and quality")
    func settingsRoundTrip() throws {
        var settings = AudioRecordingSettings()
        settings.microphoneIDs = ["mic-built-in", "mic-usb-shure"]
        settings.includeLaptopAudio = true
        settings.systemAudioMode = .selectedApps
        settings.applicationBundleIDs = ["com.apple.Safari", "com.spotify.client"]
        settings.format = .flac
        settings.quality = .studio
        settings.channelMode = .stereo
        settings.denoiseStrength = 0.75

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AudioRecordingSettings.self, from: encoded)

        #expect(decoded == settings)
        #expect(decoded.microphoneIDs.count == 2)
        #expect(decoded.includeLaptopAudio)
        #expect(decoded.format.isLossless)
        #expect(decoded.quality.sampleRate == 48_000)
        #expect(decoded.quality.pcmBitDepth == 24)
    }

    @Test("Exports audio to every supported lossless and compressed format")
    func exportAllSupportedFormats() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("source.wav")
        try writeSineWAV(to: sourceURL, frequency: 440, amplitude: 0.35, durationSeconds: 0.8, sampleRate: 48_000, channels: 2)

        for format in AudioRecordingFormat.exportableCases {
            let outputURL = dir.appendingPathComponent("exported-\(format.rawValue).\(format.fileExtension)")
            let duration = try await AudioRecordingExporter.exportFile(
                from: sourceURL,
                to: outputURL,
                format: format,
                quality: .high,
                channelMode: .stereo
            )

            #expect(FileManager.default.fileExists(atPath: outputURL.path), "Missing output for \(format.rawValue)")
            #expect(duration > 0.7 && duration < 0.95, "Unexpected duration \(duration) for \(format.rawValue)")

            let asset = AVURLAsset(url: outputURL)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            #expect(!tracks.isEmpty, "No audio track readable in \(format.rawValue)")
            let loadedDuration = CMTimeGetSeconds(try await asset.load(.duration))
            #expect(loadedDuration > 0.6, "Readable duration too short for \(format.rawValue): \(loadedDuration)")
        }
    }

    @Test("Mixes multiple inputs with differing sample rates and start offsets without clipping")
    func multiStreamMixdownAndSoftLimiting() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Mic 1: 44.1 kHz mono starting at 0.0s
        let mic1URL = dir.appendingPathComponent("mic1.caf")
        try writeSineWAV(to: mic1URL, frequency: 440, amplitude: 0.75, durationSeconds: 0.6, sampleRate: 44_100, channels: 1)

        // Laptop audio / Mic 2: 48 kHz stereo starting at 0.3s
        let laptopURL = dir.appendingPathComponent("laptop.caf")
        try writeSineWAV(to: laptopURL, frequency: 880, amplitude: 0.75, durationSeconds: 0.6, sampleRate: 48_000, channels: 2)

        let mixedURL = dir.appendingPathComponent("mixed.wav")
        let duration = try await AudioRecordingExporter.mixAndExport(
            streams: [
                RecordedAudioStream(url: mic1URL, startOffsetSeconds: 0.0),
                RecordedAudioStream(url: laptopURL, startOffsetSeconds: 0.3),
            ],
            to: mixedURL,
            format: .wav,
            quality: .studio,
            channelMode: .stereo
        )

        #expect(duration >= 0.85 && duration <= 0.95)
        let (channels, sampleRate) = try await AudioRecordingExporter.readFloatSamples(from: mixedURL)
        #expect(channels.count == 2)
        #expect(sampleRate == 48_000)

        let peak = channels[0].map(abs).max() ?? 0
        #expect(peak > 0.9 && peak <= 1.0, "Mixed peak should be cleanly soft-limited within 1.0, got \(peak)")
    }

    @Test("Post-recording denoiser reduces stationary noise floor while preserving active signal")
    func denoiserImprovesSNR() async throws {
        let sampleRate = 48_000.0
        let totalSeconds = 2.0
        let totalSamples = Int(sampleRate * totalSeconds)

        // Deterministic pseudo-random stationary background hiss (amplitude ~0.04)
        // plus a strong 600 Hz tonal voice-band signal in the middle second [0.6s .. 1.4s].
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextNoise() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float((state >> 33) & 0x7FFF_FFFF) / Float(0x7FFF_FFFF)
            return (unit * 2.0 - 1.0) * 0.04
        }

        var noisy = [Float](repeating: 0, count: totalSamples)
        let signalStart = Int(0.6 * sampleRate)
        let signalEnd = Int(1.4 * sampleRate)
        for i in 0..<totalSamples {
            let n = nextNoise()
            let tone: Float = (i >= signalStart && i < signalEnd)
                ? Float(sin(2.0 * .pi * 600.0 * Double(i) / sampleRate)) * 0.5
                : 0.0
            noisy[i] = n + tone
        }

        let denoised = AudioDenoiser.denoiseChannel(noisy, sampleRate: sampleRate, strength: 0.75)
        #expect(denoised.count == noisy.count)

        func rms(_ slice: ArraySlice<Float>) -> Float {
            let sumSq = slice.reduce(0.0 as Float) { $0 + $1 * $1 }
            return sqrt(sumSq / Float(max(1, slice.count)))
        }

        // Measure quiet segment [0.1s .. 0.45s] vs active signal segment [0.7s .. 1.3s].
        let quietRange = Int(0.1 * sampleRate)..<Int(0.45 * sampleRate)
        let activeRange = Int(0.7 * sampleRate)..<Int(1.3 * sampleRate)

        let noiseBefore = rms(noisy[quietRange])
        let noiseAfter = rms(denoised[quietRange])
        let signalBefore = rms(noisy[activeRange])
        let signalAfter = rms(denoised[activeRange])

        let snrBeforeDB = 20.0 * log10(Double(signalBefore / max(1e-7, noiseBefore)))
        let snrAfterDB = 20.0 * log10(Double(signalAfter / max(1e-7, noiseAfter)))

        #expect(noiseAfter < noiseBefore * 0.45, "Expected significant noise reduction: before=\(noiseBefore), after=\(noiseAfter)")
        #expect(signalAfter > signalBefore * 0.75, "Expected active signal preserved: before=\(signalBefore), after=\(signalAfter)")
        #expect(snrAfterDB > snrBeforeDB + 6.0, "Expected >6 dB SNR improvement: before=\(snrBeforeDB) dB, after=\(snrAfterDB) dB")
    }

    @MainActor
    @Test("Document persistence, LibraryIndex, resolver, and non-destructive denoise/revert work end-to-end")
    func documentIntegrationAndDenoiseLifecycle() async throws {
        let docURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecDoc-\(UUID().uuidString).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: docURL) }

        let document = try ProjectDocument.create(at: docURL)
        defer { Task { @MainActor in await document.close() } }
        let context = document.container.mainContext

        let project = AudioRecordingProject(name: "Podcast Interview")
        var settings = project.settings
        settings.format = .wav
        settings.quality = .studio
        settings.microphoneIDs = ["mic-1", "mic-2"]
        settings.includeLaptopAudio = true
        project.settings = settings
        context.insert(project)

        let relPath = "\(ProjectStorage.MediaKind.audioRecordings.rawValue)/\(project.id.uuidString)/take1.wav"
        let absURL = document.storage.absoluteURL(for: relPath)
        try FileManager.default.createDirectory(at: absURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeSineWAV(to: absURL, frequency: 520, amplitude: 0.3, durationSeconds: 1.0, sampleRate: 48_000, channels: 2)

        let take = AudioRecordingTake(
            name: "Podcast Interview 1",
            audioFilePath: relPath,
            durationSeconds: 1.0,
            format: .wav,
            quality: .studio,
            channelMode: .stereo,
            inputSummary: "2 Microphones + Laptop Audio",
            project: project
        )
        context.insert(take)
        try context.save()

        // LibraryIndex & Footage cells
        let index = LibraryIndex(audioRecordings: [project])
        let itemID = LibraryItemID(kind: .audioRecording, id: project.id)
        #expect(index.rows().count == 1)
        #expect(index.versions(for: itemID).map(\.label) == ["v1"])
        let cells = index.footage(for: itemID)
        #expect(cells.count == 1)
        #expect(cells.first?.kind == .audio)
        #expect(cells.first?.mediaURL == absURL)

        // Media resolver & caption audio resolution
        let resolver = DocumentMediaResolver(document: document, width: 1920, height: 1080, fps: 30)
        let resolved = try await resolver.resolve(take.clipSource)
        #expect(resolved.fileURL == absURL)
        #expect(CaptionAudioSource.resolve(take.clipSource.id, context: context)?.url == absURL)

        // Apply post-recording denoise non-destructively
        try await AudioRecordingSession.shared.applyDenoise(to: take, strength: 0.65, document: document)
        #expect(take.isDenoiseApplied)
        #expect(take.audioFilePath != take.originalAudioFilePath)
        #expect(FileManager.default.fileExists(atPath: take.audioURL.path))
        #expect(FileManager.default.fileExists(atPath: take.originalAudioURL.path))

        // Revert to original
        try AudioRecordingSession.shared.revertDenoise(for: take, document: document)
        #expect(!take.isDenoiseApplied)
        #expect(take.audioFilePath == take.originalAudioFilePath)
    }
}
