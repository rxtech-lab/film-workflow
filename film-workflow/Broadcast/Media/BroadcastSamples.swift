import Accelerate
@preconcurrency import AVFoundation
import CoreImage

/// Consumers may retain a frame, but must not mutate its buffers. One audio
/// block covers exactly the same interval as its video frame.
nonisolated struct BroadcastFrame: @unchecked Sendable {
    static let fps = 30
    static let rate = 48_000
    static let samples = rate / fps
    static let width = 1_280
    static let height = 720
    static let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!

    let video: CVPixelBuffer
    let audio: AVAudioPCMBuffer
    let time: CMTime
}

/// A short history per producer. Match the host clock, never the time a
/// capture callback happened to arrive. Static windows keep their last frame
/// until ScreenCaptureKit reports a blank or stopped stream.
nonisolated final class BroadcastSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var images: [(time: Double, image: CIImage)] = []
    private var blocks: [(start: Int, buffer: AVAudioPCMBuffer)] = []

    // Each audio producer has one serial callback queue.
    private var converter: AVAudioConverter?

    func clear() {
        lock.withLock {
            images.removeAll()
            blocks.removeAll()
        }
    }

    func append(_ image: CIImage, at time: Double) {
        lock.withLock {
            // Coalesce faster camera rates into the next output tick. The
            // 100 ms presentation delay must fit even for a 60 fps webcam.
            // Host-clock round trips can put an exact tick a few ns late.
            let fps = Double(BroadcastFrame.fps)
            let tick = ceil((time - 0.000_001) * fps)
            if let last = images.last {
                guard time >= last.time else { return }
                if ceil((last.time - 0.000_001) * fps) == tick { images.removeLast() }
            }
            images.append((time, image))
            // Leave space for the producer in ScreenCaptureKit's eight-surface pool.
            if images.count > 5 { images.removeFirst() }
        }
    }

    func image(at time: Double) -> CIImage? {
        lock.withLock { images.last(where: { $0.time <= time + 0.000_001 })?.image }
    }

    /// Called from the input's audio callback queue. Copy out of the system
    /// buffer before returning it to the microphone or Core Audio process tap.
    @discardableResult
    func append(_ sample: CMSampleBuffer, at time: Double) -> Bool {
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0, count <= BroadcastFrame.rate,
              let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              asbd.pointee.mFormatID == kAudioFormatLinearPCM, asbd.pointee.mSampleRate >= 8_000 else { return false }
        guard let format = AVAudioFormat(streamDescription: asbd) else { return false }
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return false }
        input.frameLength = input.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                                                          into: input.mutableAudioBufferList) == noErr else { return false }
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: BroadcastFrame.format)
            converter?.primeMethod = .none
        }
        let capacity = ceil(Double(count * BroadcastFrame.rate) / format.sampleRate) + 64
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: BroadcastFrame.format, frameCapacity: AVAudioFrameCount(capacity)) else { return false }
        var sent = false
        let result = converter.convert(to: output, error: nil) { _, status in
            if sent { status.pointee = .noDataNow; return nil }
            sent = true
            status.pointee = .haveData
            return input
        }
        guard result != .error, output.frameLength > 0 else { return false }
        append(output, at: time)
        return true
    }

    func append(_ block: AVAudioPCMBuffer, at time: Double) {
        var start = Int((time * Double(BroadcastFrame.rate)).rounded())
        lock.withLock {
            // Absorb rounding at converter boundaries without accumulating
            // drift relative to the source clock.
            if let last = blocks.last {
                let end = last.start + Int(last.buffer.frameLength)
                if abs(start - end) <= 2 { start = end }
            }
            blocks.append((start, block))
            while let oldest = blocks.first, oldest.start < start - BroadcastFrame.rate / 2 || blocks.count > 256 {
                blocks.removeFirst()
            }
        }
    }

    /// The loudest sample of either channel within one video frame, before any gain.
    func peak(tick: Int) -> Float {
        let start = tick * BroadcastFrame.samples, end = start + BroadcastFrame.samples
        return lock.withLock { blocks }.reduce(0) { loudest, block in
            let lo = max(start, block.start), hi = min(end, block.start + Int(block.buffer.frameLength))
            guard lo < hi else { return loudest }
            return max(loudest, Self.peak(block.buffer, channel: 0, from: lo - block.start, count: hi - lo),
                       Self.peak(block.buffer, channel: 1, from: lo - block.start, count: hi - lo))
        }
    }

    static func peak(_ buffer: AVAudioPCMBuffer, channel: Int, from start: Int = 0, count: Int = BroadcastFrame.samples) -> Float {
        guard let data = buffer.floatChannelData, channel < Int(buffer.format.channelCount),
              start + count <= Int(buffer.frameLength) else { return 0 }
        var value: Float = 0
        vDSP_maxmgv(data[channel] + start, 1, &value, vDSP_Length(count))
        return value
    }

    static func mix(tick: Int, tracks: [(BroadcastSamples, Double)]) -> AVAudioPCMBuffer {
        let output = AVAudioPCMBuffer(pcmFormat: BroadcastFrame.format, frameCapacity: AVAudioFrameCount(BroadcastFrame.samples))!
        output.frameLength = output.frameCapacity
        let channels = output.floatChannelData!
        let start = tick * BroadcastFrame.samples
        let end = start + BroadcastFrame.samples
        for channel in 0..<2 {
            channels[channel].initialize(repeating: 0, count: BroadcastFrame.samples)
        }
        for (track, level) in tracks {
            let blocks = track.lock.withLock { track.blocks }
            for block in blocks {
                let lo = max(start, block.start)
                let hi = min(end, block.start + Int(block.buffer.frameLength))
                guard lo < hi, let data = block.buffer.floatChannelData else { continue }
                for channel in 0..<2 {
                    for i in lo..<hi {
                        channels[channel][i - start] += data[channel][i - block.start] * Float(level)
                    }
                }
            }
        }
        for channel in 0..<2 {
            for i in 0..<BroadcastFrame.samples {
                channels[channel][i] = min(1, max(-1, channels[channel][i]))
            }
        }
        return output
    }
}
