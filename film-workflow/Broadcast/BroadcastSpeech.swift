@preconcurrency import AVFoundation
import Foundation
import Observation
import Speech

/// Bounded handoff from the program mix. Speech work must never delay output.
nonisolated final class BroadcastSpeechInput: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: AsyncStream<AVAudioPCMBuffer>.Continuation?

    func open() -> AsyncStream<AVAudioPCMBuffer> {
        let pair = AsyncStream.makeStream(of: AVAudioPCMBuffer.self, bufferingPolicy: .bufferingNewest(12))
        lock.withLock {
            sink?.finish()
            sink = pair.continuation
        }
        return pair.stream
    }

    func close() {
        lock.withLock {
            sink?.finish()
            sink = nil
        }
    }

    func submit(_ buffer: AVAudioPCMBuffer) {
        _ = lock.withLock { sink?.yield(buffer) }
    }

    static func convert(_ buffers: AsyncStream<AVAudioPCMBuffer>, to format: AVAudioFormat,
                        sink: AsyncStream<AnalyzerInput>.Continuation) async {
        defer { sink.finish() }
        var converter: AVAudioConverter?
        for await pcm in buffers {
            if Task.isCancelled { return }
            if converter == nil { converter = AVAudioConverter(from: pcm.format, to: format) }
            let capacity = ceil(Double(pcm.frameLength) * format.sampleRate / pcm.format.sampleRate)
            guard let converter, let output = AVAudioPCMBuffer(pcmFormat: format,
                                                               frameCapacity: AVAudioFrameCount(capacity) + 32) else { return }
            var supplied = false
            let result = converter.convert(to: output, error: nil) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return pcm
            }
            if result != .error && output.frameLength > 0 {
                sink.yield(AnalyzerInput(buffer: output))
            }
        }
    }
}

@MainActor @Observable
final class BroadcastSpeech {
    let input = BroadcastSpeechInput()
    private var task: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private(set) var partial = ""
    private(set) var status = "Local speech is off"
    private(set) var listening = false
    private(set) var canInstall = false

    func stop() {
        input.close()
        task?.cancel()
        task = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
        listening = false
        canInstall = false
        partial = ""
        status = "Local speech is off"
    }

    func start(language: String, install: Bool = false, onPhrase: @escaping (String) -> Void) {
        stop()
        status = "Checking local speech…"
        task = Task {
            do {
                guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(
                    equivalentTo: Locale(identifier: language)
                ) else {
                    if !Task.isCancelled { status = "Local speech unavailable for \(language)" }
                    return
                }
                try Task.checkCancellation()
                let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
                // A usable local model can still report .supported. A nil request
                // means all assets are already present. Only install on user action.
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try Task.checkCancellation()
                    guard install else {
                        canInstall = true
                        status = "Speech model not installed · \(locale.identifier)"
                        return
                    }
                    status = "Installing speech model…"
                    try await request.downloadAndInstall()
                    try Task.checkCancellation()
                }
                guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                    if !Task.isCancelled { status = "No compatible speech audio format" }
                    return
                }
                try Task.checkCancellation()
                let analyzer = SpeechAnalyzer(modules: [transcriber])
                self.analyzer = analyzer
                let (stream, sink) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(12))
                try await analyzer.start(inputSequence: stream)
                try Task.checkCancellation()
                let buffers = input.open()
                let worker = Task.detached(priority: .utility) {
                    await BroadcastSpeechInput.convert(buffers, to: format, sink: sink)
                }
                defer { worker.cancel() }
                status = "Listening to program · \(locale.identifier)"
                listening = true
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    let text = String(result.text.characters)
                    partial = result.isFinal ? "" : text
                    if result.isFinal { onPhrase(text) }
                }
                if !Task.isCancelled { status = "Local speech ended" }
            } catch {
                guard !Task.isCancelled else { return }
                status = "Speech unavailable · \(error.localizedDescription)"
            }
            if !Task.isCancelled {
                input.close()
                listening = false
                partial = ""
                analyzer = nil
            }
        }
    }
}
