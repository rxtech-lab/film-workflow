@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// Real-time H.264 + AAC. Session timestamps are those of the program frame,
/// including after skipped ticks, rather than the time the writer became ready.
nonisolated final class BroadcastRecorder: @unchecked Sendable {
    typealias WriterFactory = (URL) throws -> AVAssetWriter
    let url: URL
    private let queue = DispatchQueue(label: "rx.broadcast.file", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput
    private var first: CMTime?
    private var last: CMTime?
    private var failed: Error?
    private var blockedSince: CMTime?
    var onError: (@Sendable (String) -> Void)?

    func makeSink() -> BroadcastFrameSink {
        BroadcastFrameSink(queue: queue, capacity: 8, overflow: { [weak self] in
            self?.queue.async { [weak self] in
                self?.fail(BroadcastOutputError("Recording stopped because the disk could not keep up."))
            }
        }) { [weak self] frame, _ in self?.write(frame) }
    }

    static func defaultWriter(_ url: URL) throws -> AVAssetWriter {
        try AVAssetWriter(outputURL: url, fileType: .mov)
    }

    init(folder: URL, makeWriter: WriterFactory = BroadcastRecorder.defaultWriter) throws {
        let stamp = Date().formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
        url = folder.appendingPathComponent("Broadcast \(stamp) \(UUID().uuidString.prefix(6)).mov")
        writer = try makeWriter(url)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1280, AVVideoHeightKey: 720,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoAllowFrameReorderingKey: false
            ]
        ])
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2,
            AVSampleRateKey: 48_000, AVEncoderBitRateKey: 160_000
        ])
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        for input in [video, audio] {
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw BroadcastOutputError("The recording format is unavailable.") }
            writer.add(input)
        }
        guard writer.startWriting() else {
            throw writer.error ?? BroadcastOutputError("Cannot create a recording here.")
        }
    }

    private func write(_ frame: BroadcastFrame) {
        guard failed == nil else { return }
        guard writer.status == .writing else {
            return fail(writer.error ?? BroadcastOutputError("The recording stopped unexpectedly."))
        }
        guard video.isReadyForMoreMediaData, audio.isReadyForMoreMediaData else {
            if let blockedSince {
                if (frame.time - blockedSince).seconds > 1 {
                    fail(BroadcastOutputError("Recording stopped because the encoder could not keep up."))
                }
            } else { blockedSince = frame.time }
            return
        }
        blockedSince = nil
        if first == nil {
            first = frame.time
            writer.startSession(atSourceTime: frame.time)
        }
        guard let sample = Self.sample(frame.audio, time: frame.time),
              pixels.append(frame.video, withPresentationTime: frame.time), audio.append(sample) else {
            return fail(writer.error ?? BroadcastOutputError("Cannot write the recording. Check available disk space."))
        }
        last = frame.time
    }

    private static func sample(_ pcm: AVAudioPCMBuffer, time: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: pcm.format.formatDescription,
                                   sampleCount: Int(pcm.frameLength), sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
              let sample, CMSampleBufferSetDataBufferFromAudioBufferList(
                sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                flags: 0, bufferList: pcm.audioBufferList
              ) == noErr, CMSampleBufferSetDataReady(sample) == noErr else { return nil }
        return sample
    }

    private func fail(_ error: Error) {
        guard failed == nil else { return }
        failed = error
        onError?(error.localizedDescription)
    }

    func finish() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard let last, writer.status == .writing else {
                    if writer.status == .writing { writer.cancelWriting() }
                    continuation.resume(throwing: writer.error ?? failed ?? BroadcastOutputError("No frames were recorded."))
                    return
                }
                video.markAsFinished()
                audio.markAsFinished()
                writer.endSession(atSourceTime: last + CMTime(value: 1, timescale: 30))
                writer.finishWriting { [self] in
                    if let error = writer.error ?? failed { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        }
    }
}
