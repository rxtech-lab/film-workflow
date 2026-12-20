@preconcurrency import AVFoundation
import AudioToolbox
import Foundation

nonisolated struct RecordedAudioStream: Sendable {
    var url: URL
    var startOffsetSeconds: Double
    var gain: Float = 1.0
}

nonisolated enum AudioExportError: LocalizedError {
    case noAudioInput
    case unreadableSource(URL)
    case encoderSetupFailed(String)
    case encodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAudioInput:
            return "No audio samples were captured."
        case .unreadableSource(let url):
            return "Could not read audio from \(url.lastPathComponent)."
        case .encoderSetupFailed(let detail):
            return "Could not configure audio encoder: \(detail)"
        case .encodingFailed(let detail):
            return "Audio export failed: \(detail)"
        }
    }
}

/// Encodes audio files and multi-input PCM streams into lossless (WAV, ALAC, FLAC, AIFF, CAF)
/// and compressed (M4A/AAC) formats using native Apple AudioToolbox & AVFoundation encoders.
nonisolated enum AudioRecordingExporter {
    private static let chunkFrames: AVAudioFrameCount = 32_768

    /// Exports an existing audio file to another format/quality/channel configuration.
    @concurrent
    static func exportFile(
        from sourceURL: URL,
        to destinationURL: URL,
        format: AudioRecordingFormat,
        quality: AudioRecordingQuality,
        channelMode: AudioRecordingChannelMode,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Double {
        let streams = [RecordedAudioStream(url: sourceURL, startOffsetSeconds: 0, gain: 1.0)]
        return try await mixAndExport(
            streams: streams,
            to: destinationURL,
            format: format,
            quality: quality,
            channelMode: channelMode,
            progress: progress
        )
    }

    /// Mixes one or more recorded audio streams aligned by `startOffsetSeconds` and writes
    /// the result in `format` with `quality` and `channelMode`.
    @concurrent
    static func mixAndExport(
        streams: [RecordedAudioStream],
        to destinationURL: URL,
        format: AudioRecordingFormat,
        quality: AudioRecordingQuality,
        channelMode: AudioRecordingChannelMode,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Double {
        let effectiveSampleRate = effectiveSampleRate(for: format, quality: quality)
        let channels = channelMode.channelCount
        guard let processingFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(effectiveSampleRate),
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            throw AudioExportError.encoderSetupFailed("Unsupported processing format.")
        }

        // Open each stream and prepare a converter if its native format differs from target.
        struct OpenedStream {
            let reader: AudioChunkReader
            let startFrame: Int64
            let lengthFrames: Int64
            let gain: Float
        }

        var opened: [OpenedStream] = []
        var totalFrames: Int64 = 0

        for stream in streams {
            guard FileManager.default.fileExists(atPath: stream.url.path) else { continue }
            guard let reader = try? AudioChunkReader(url: stream.url, targetFormat: processingFormat),
                  reader.estimatedOutputFrames > 0 else { continue }
            let startFrame = max(0, Int64((stream.startOffsetSeconds * Double(effectiveSampleRate)).rounded()))
            opened.append(OpenedStream(
                reader: reader,
                startFrame: startFrame,
                lengthFrames: reader.estimatedOutputFrames,
                gain: stream.gain
            ))
            totalFrames = max(totalFrames, startFrame + reader.estimatedOutputFrames)
        }

        guard !opened.isEmpty, totalFrames > 0 else {
            throw AudioExportError.noAudioInput
        }

        // Prepare destination directory & remove any existing file at destinationURL.
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let writer = try AudioFormatWriter(
            url: destinationURL,
            format: format,
            quality: quality,
            sampleRate: effectiveSampleRate,
            channels: channels,
            processingFormat: processingFormat
        )

        let applySoftLimiter = opened.count > 1
        var cursor: Int64 = 0
        var writtenTotal: Int64 = 0

        guard let mixBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: chunkFrames),
              let streamBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: chunkFrames)
        else {
            throw AudioExportError.encoderSetupFailed("Could not allocate audio buffers.")
        }

        // Track sequential read positions per stream.
        var streamReadFrames = Array(repeating: Int64(0), count: opened.count)

        do {
            while cursor < totalFrames {
                try Task.checkCancellation()
                let framesToProcess = Int(min(Int64(chunkFrames), totalFrames - cursor))
                mixBuffer.frameLength = AVAudioFrameCount(framesToProcess)
                if let channelData = mixBuffer.floatChannelData {
                    for c in 0..<channels {
                        channelData[c].initialize(repeating: 0, count: framesToProcess)
                    }
                }

                var chunkHasData = false
                for idx in opened.indices {
                    let item = opened[idx]
                    let streamStart = item.startFrame
                    let streamEnd = streamStart + item.lengthFrames
                    let overlapStart = max(cursor, streamStart)
                    let overlapEnd = min(cursor + Int64(framesToProcess), streamEnd)
                    guard overlapEnd > overlapStart else { continue }

                    let needed = Int(overlapEnd - overlapStart)
                    let destOffset = Int(overlapStart - cursor)

                    // Advance if needed (normally already aligned).
                    let targetLocalOffset = overlapStart - streamStart
                    if targetLocalOffset > streamReadFrames[idx] {
                        let skip = Int(targetLocalOffset - streamReadFrames[idx])
                        _ = try item.reader.read(into: streamBuffer, maxFrames: skip)
                        streamReadFrames[idx] += Int64(skip)
                    }

                    let got = try item.reader.read(into: streamBuffer, maxFrames: needed)
                    streamReadFrames[idx] += Int64(got)
                    guard got > 0,
                          let srcData = streamBuffer.floatChannelData,
                          let dstData = mixBuffer.floatChannelData else { continue }

                    chunkHasData = true
                    let gain = item.gain
                    for c in 0..<channels {
                        let src = srcData[c]
                        let dst = dstData[c]
                        for i in 0..<got {
                            dst[destOffset + i] += src[i] * gain
                        }
                    }
                }

                if applySoftLimiter, let dstData = mixBuffer.floatChannelData {
                    for c in 0..<channels {
                        let dst = dstData[c]
                        for i in 0..<framesToProcess {
                            dst[i] = softLimit(dst[i])
                        }
                    }
                }

                // Write chunk even if silent gap between streams so timing stays exact.
                if chunkHasData || cursor < totalFrames {
                    try await writer.write(mixBuffer)
                    writtenTotal += Int64(framesToProcess)
                }

                cursor += Int64(framesToProcess)
                progress?(min(1.0, Double(cursor) / Double(totalFrames)))
            }

            try await writer.finish()
        } catch {
            writer.cancel()
            try? fm.removeItem(at: destinationURL)
            throw error
        }

        return Double(writtenTotal) / Double(effectiveSampleRate)
    }

    /// Writes float32 non-interleaved channel arrays directly into any supported format.
    @concurrent
    static func writeSamples(
        channels channelSamples: [[Float]],
        sampleRate: Int,
        to destinationURL: URL,
        format: AudioRecordingFormat,
        quality: AudioRecordingQuality,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Double {
        guard !channelSamples.isEmpty, let frameCount = channelSamples.first?.count, frameCount > 0 else {
            throw AudioExportError.noAudioInput
        }
        let channels = channelSamples.count
        let targetRate = effectiveSampleRate(for: format, quality: quality)
        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            throw AudioExportError.encoderSetupFailed("Invalid sample format.")
        }

        // If sample rate matches target, write straight through; otherwise write temp CAF and resample.
        if sampleRate != targetRate {
            let tempURL = FileStorage.temporaryFileURL(extension: "caf")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            try writePCMCAF(channels: channelSamples, format: sourceFormat, to: tempURL)
            return try await exportFile(
                from: tempURL,
                to: destinationURL,
                format: format,
                quality: quality,
                channelMode: channels <= 1 ? .mono : .stereo,
                progress: progress
            )
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let writer = try AudioFormatWriter(
            url: destinationURL,
            format: format,
            quality: quality,
            sampleRate: targetRate,
            channels: channels,
            processingFormat: sourceFormat
        )

        guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkFrames) else {
            throw AudioExportError.encoderSetupFailed("Could not allocate output buffer.")
        }

        var offset = 0
        do {
            while offset < frameCount {
                try Task.checkCancellation()
                let count = min(Int(chunkFrames), frameCount - offset)
                buffer.frameLength = AVAudioFrameCount(count)
                if let ptrs = buffer.floatChannelData {
                    for c in 0..<channels {
                        channelSamples[c].withUnsafeBufferPointer { src in
                            guard let base = src.baseAddress else { return }
                            ptrs[c].update(from: base.advanced(by: offset), count: count)
                        }
                    }
                }
                try await writer.write(buffer)
                offset += count
                progress?(min(1.0, Double(offset) / Double(frameCount)))
            }
            try await writer.finish()
        } catch {
            writer.cancel()
            try? fm.removeItem(at: destinationURL)
            throw error
        }

        return Double(frameCount) / Double(targetRate)
    }

    /// Reads an entire audio file into non-interleaved Float32 channel arrays.
    @concurrent
    static func readFloatSamples(from url: URL) async throws -> (channels: [[Float]], sampleRate: Int) {
        let file = try AVAudioFile(forReading: url)
        let processingFormat = file.processingFormat
        let channelCount = Int(processingFormat.channelCount)
        let sampleRate = Int(processingFormat.sampleRate.rounded())
        guard channelCount > 0, sampleRate > 0 else {
            throw AudioExportError.unreadableSource(url)
        }
        let estimated = Int(max(0, file.length))
        var result = (0..<channelCount).map { _ -> [Float] in
            var arr: [Float] = []
            arr.reserveCapacity(estimated)
            return arr
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: chunkFrames) else {
            throw AudioExportError.unreadableSource(url)
        }
        while true {
            try Task.checkCancellation()
            let remaining = file.length - file.framePosition
            guard remaining > 0 else { break }
            let toRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: toRead)
            let got = Int(buffer.frameLength)
            if got == 0 { break }
            guard let ptrs = buffer.floatChannelData else { break }
            for c in 0..<channelCount {
                let slice = UnsafeBufferPointer(start: ptrs[c], count: got)
                result[c].append(contentsOf: slice)
            }
        }
        guard let firstCount = result.first?.count, firstCount > 0 else {
            throw AudioExportError.noAudioInput
        }
        return (result, sampleRate)
    }

    static func effectiveSampleRate(for format: AudioRecordingFormat, quality: AudioRecordingQuality) -> Int {
        // Apple's AAC encoder targets up to 48 kHz cleanly across all bitrate tiers.
        if format == .m4a {
            return min(quality.sampleRate, 48_000)
        }
        return quality.sampleRate
    }

    static func effectiveAACBitRate(quality: AudioRecordingQuality, channels: Int) -> Int {
        if channels <= 1 {
            return min(quality.aacBitRate, 256_000)
        }
        return quality.aacBitRate
    }

    private static func writePCMCAF(channels: [[Float]], format: AVAudioFormat, to url: URL) throws {
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let total = channels.first?.count ?? 0
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw AudioExportError.encoderSetupFailed("Could not allocate temp buffer.")
        }
        var offset = 0
        while offset < total {
            let count = min(Int(chunkFrames), total - offset)
            buffer.frameLength = AVAudioFrameCount(count)
            if let ptrs = buffer.floatChannelData {
                for c in 0..<channels.count {
                    channels[c].withUnsafeBufferPointer { src in
                        guard let base = src.baseAddress else { return }
                        ptrs[c].update(from: base.advanced(by: offset), count: count)
                    }
                }
            }
            try file.write(from: buffer)
            offset += count
        }
    }

    /// Transparent below 0.92, smoothly compresses peaks into [0.92, 1.0) so multi-input mixdowns never clip.
    @inline(__always)
    static func softLimit(_ sample: Float) -> Float {
        let absVal = abs(sample)
        guard absVal > 0.92 else { return sample }
        let sign: Float = sample < 0 ? -1 : 1
        let excess = (absVal - 0.92) / 0.08
        return sign * (0.92 + 0.08 * tanh(excess))
    }
}

// MARK: - Chunk Reader (resamples & adapts channel count on the fly)

private nonisolated final class AudioChunkReader {
    private let file: AVAudioFile
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let readBuffer: AVAudioPCMBuffer?
    private var reachedEOF = false
    let estimatedOutputFrames: Int64

    init(url: URL, targetFormat: AVAudioFormat) throws {
        let file = try AVAudioFile(forReading: url)
        self.file = file
        self.targetFormat = targetFormat
        let srcFormat = file.processingFormat
        let ratio = targetFormat.sampleRate / max(1, srcFormat.sampleRate)
        self.estimatedOutputFrames = Int64((Double(file.length) * ratio).rounded(.up))

        if srcFormat.sampleRate == targetFormat.sampleRate
            && srcFormat.channelCount == targetFormat.channelCount
            && srcFormat.commonFormat == .pcmFormatFloat32
            && !srcFormat.isInterleaved {
            self.converter = nil
            self.readBuffer = nil
        } else {
            guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat) else {
                throw AudioExportError.encoderSetupFailed("Could not convert \(url.lastPathComponent).")
            }
            self.converter = converter
            self.readBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: 8_192)
        }
    }

    func read(into outputBuffer: AVAudioPCMBuffer, maxFrames: Int) throws -> Int {
        guard maxFrames > 0, !reachedEOF else { return 0 }
        let frameCount = AVAudioFrameCount(min(maxFrames, Int(outputBuffer.frameCapacity)))
        outputBuffer.frameLength = 0

        guard let converter, let readBuffer else {
            let remaining = file.length - file.framePosition
            guard remaining > 0 else {
                reachedEOF = true
                return 0
            }
            let toRead = AVAudioFrameCount(min(Int64(frameCount), remaining))
            try file.read(into: outputBuffer, frameCount: toRead)
            if outputBuffer.frameLength == 0 || file.framePosition >= file.length { reachedEOF = true }
            return Int(outputBuffer.frameLength)
        }

        outputBuffer.frameLength = frameCount
        var readError: Error?
        let status = converter.convert(to: outputBuffer, error: nil) { _, outStatus in
            if self.reachedEOF {
                outStatus.pointee = .endOfStream
                return nil
            }
            let remaining = self.file.length - self.file.framePosition
            guard remaining > 0 else {
                self.reachedEOF = true
                outStatus.pointee = .endOfStream
                return nil
            }
            let toRead = AVAudioFrameCount(min(Int64(readBuffer.frameCapacity), remaining))
            readBuffer.frameLength = 0
            do {
                try self.file.read(into: readBuffer, frameCount: toRead)
                if readBuffer.frameLength == 0 {
                    self.reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return readBuffer
            } catch {
                readError = error
                self.reachedEOF = true
                outStatus.pointee = .endOfStream
                return nil
            }
        }
        if let readError { throw readError }
        if status == .endOfStream { reachedEOF = true }
        return Int(outputBuffer.frameLength)
    }
}

// MARK: - Format Writer (WAV, AIFF, CAF, FLAC via AVAudioFile/ExtAudioFile; ALAC & M4A via AVAssetWriter)

private nonisolated final class AudioFormatWriter {
    private enum Backend {
        case audioFile(AVAudioFile)
        case extAudioFile(ExtAudioFileRef, AVAudioFormat)
        case assetWriter(AVAssetWriter, AVAssetWriterInput, AVAudioFormat, CMAudioFormatDescription)
    }

    private var backend: Backend
    private let sampleRate: Int
    private var writtenFrames: Int64 = 0

    init(
        url: URL,
        format: AudioRecordingFormat,
        quality: AudioRecordingQuality,
        sampleRate: Int,
        channels: Int,
        processingFormat: AVAudioFormat
    ) throws {
        self.sampleRate = sampleRate
        let bitDepth = quality.pcmBitDepth

        switch format {
        case .wav:
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(sampleRate),
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: bitDepth,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            self.backend = .audioFile(file)

        case .aiff:
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(sampleRate),
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: bitDepth,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: true,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            self.backend = .audioFile(file)

        case .caf:
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(sampleRate),
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: bitDepth,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            self.backend = .audioFile(file)

        case .flac:
            var outputASBD = AudioStreamBasicDescription()
            outputASBD.mSampleRate = Double(sampleRate)
            outputASBD.mFormatID = kAudioFormatFLAC
            outputASBD.mFormatFlags = bitDepth >= 24 ? kAppleLosslessFormatFlag_24BitSourceData : kAppleLosslessFormatFlag_16BitSourceData
            outputASBD.mBytesPerPacket = 0
            outputASBD.mFramesPerPacket = 4096
            outputASBD.mBytesPerFrame = 0
            outputASBD.mChannelsPerFrame = UInt32(channels)
            outputASBD.mBitsPerChannel = 0
            outputASBD.mReserved = 0

            var extFile: ExtAudioFileRef?
            let createStatus = ExtAudioFileCreateWithURL(
                url as CFURL,
                kAudioFileFLACType,
                &outputASBD,
                nil,
                AudioFileFlags.eraseFile.rawValue,
                &extFile
            )
            guard createStatus == noErr, let extFile else {
                throw AudioExportError.encoderSetupFailed("FLAC encoder unavailable (status \(createStatus)).")
            }

            var clientASBD = processingFormat.streamDescription.pointee
            let propStatus = ExtAudioFileSetProperty(
                extFile,
                kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                &clientASBD
            )
            guard propStatus == noErr else {
                ExtAudioFileDispose(extFile)
                throw AudioExportError.encoderSetupFailed("Could not configure FLAC client format (status \(propStatus)).")
            }
            self.backend = .extAudioFile(extFile, processingFormat)

        case .alac, .m4a:
            let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
            let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)

            let outputSettings: [String: Any]
            if format == .alac {
                outputSettings = [
                    AVFormatIDKey: kAudioFormatAppleLossless,
                    AVSampleRateKey: Double(sampleRate),
                    AVNumberOfChannelsKey: channels,
                    AVEncoderBitDepthHintKey: bitDepth,
                    AVChannelLayoutKey: layoutData,
                ]
            } else {
                outputSettings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: Double(sampleRate),
                    AVNumberOfChannelsKey: channels,
                    AVEncoderBitRateKey: AudioRecordingExporter.effectiveAACBitRate(quality: quality, channels: channels),
                    AVChannelLayoutKey: layoutData,
                ]
            }

            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw AudioExportError.encoderSetupFailed("\(format.displayName) encoder rejected settings.")
            }
            writer.add(input)
            guard writer.startWriting() else {
                throw AudioExportError.encoderSetupFailed(writer.error?.localizedDescription ?? "Writer failed to start.")
            }
            writer.startSession(atSourceTime: .zero)

            guard let interleavedFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(sampleRate),
                channels: AVAudioChannelCount(channels),
                interleaved: true
            ) else {
                throw AudioExportError.encoderSetupFailed("Could not build PCM format.")
            }
            var asbd = interleavedFormat.streamDescription.pointee
            var desc: CMAudioFormatDescription?
            let descStatus = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &desc
            )
            guard descStatus == noErr, let desc else {
                throw AudioExportError.encoderSetupFailed("Could not create audio format description.")
            }
            self.backend = .assetWriter(writer, input, interleavedFormat, desc)
        }
    }

    func write(_ buffer: AVAudioPCMBuffer) async throws {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }

        switch backend {
        case .audioFile(let file):
            try file.write(from: buffer)

        case .extAudioFile(let extFile, _):
            let status = ExtAudioFileWrite(extFile, UInt32(frames), buffer.audioBufferList)
            guard status == noErr else {
                throw AudioExportError.encodingFailed("FLAC write failed (status \(status)).")
            }

        case .assetWriter(let writer, let input, let interleavedFormat, let desc):
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(4))
            }
            let sampleBuffer = try makeInterleavedSampleBuffer(
                from: buffer,
                interleavedFormat: interleavedFormat,
                formatDescription: desc,
                presentationFrame: writtenFrames
            )
            guard input.append(sampleBuffer) else {
                throw AudioExportError.encodingFailed(writer.error?.localizedDescription ?? "Audio encoder rejected sample buffer.")
            }
        }
        writtenFrames += Int64(frames)
    }

    func finish() async throws {
        switch backend {
        case .audioFile:
            break
        case .extAudioFile(let extFile, _):
            let status = ExtAudioFileDispose(extFile)
            guard status == noErr else {
                throw AudioExportError.encodingFailed("Failed to finalize FLAC file (status \(status)).")
            }
        case .assetWriter(let writer, let input, _, _):
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw AudioExportError.encodingFailed(writer.error?.localizedDescription ?? "Audio writer did not complete.")
            }
        }
    }

    func cancel() {
        switch backend {
        case .audioFile:
            break
        case .extAudioFile(let extFile, _):
            ExtAudioFileDispose(extFile)
        case .assetWriter(let writer, _, _, _):
            writer.cancelWriting()
        }
    }

    private func makeInterleavedSampleBuffer(
        from nonInterleaved: AVAudioPCMBuffer,
        interleavedFormat: AVAudioFormat,
        formatDescription: CMAudioFormatDescription,
        presentationFrame: Int64
    ) throws -> CMSampleBuffer {
        let frames = Int(nonInterleaved.frameLength)
        let channels = Int(interleavedFormat.channelCount)
        let totalSamples = frames * channels
        let byteCount = totalSamples * MemoryLayout<Float>.size

        var interleaved = [Float](repeating: 0, count: totalSamples)
        if let src = nonInterleaved.floatChannelData {
            if channels == 1 {
                interleaved.withUnsafeMutableBufferPointer { dst in
                    guard let base = dst.baseAddress else { return }
                    base.update(from: src[0], count: frames)
                }
            } else {
                for i in 0..<frames {
                    for c in 0..<channels {
                        interleaved[i * channels + c] = src[c][i]
                    }
                }
            }
        }

        var blockBuffer: CMBlockBuffer?
        let createBlock = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard createBlock == kCMBlockBufferNoErr, let blockBuffer else {
            throw AudioExportError.encodingFailed("Could not allocate sample block buffer.")
        }

        let replaceStatus = interleaved.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            throw AudioExportError.encodingFailed("Could not copy audio bytes.")
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: CMTime(value: presentationFrame, timescale: CMTimeScale(sampleRate)),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: frames,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            throw AudioExportError.encodingFailed("Could not create audio sample buffer.")
        }
        return sampleBuffer
    }
}
