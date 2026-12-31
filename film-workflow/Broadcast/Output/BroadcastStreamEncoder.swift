@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// A new encoder for every accepted publish. No frame crosses the connection
/// boundary. The first video packet must carry its own H.264 parameter sets.
nonisolated final class BroadcastStreamEncoder {
    private let session: VTCompressionSession
    private let audio: AVAudioConverter
    private let compressed: AVAudioCompressedBuffer
    private var start: CMTime?
    private var nextAudioSample: Int64 = 0
    private var previousEnd: Int64 = 0
    private let streamID: UInt32

    private static let unavailable = BroadcastOutputError("Cannot start the H.264 or AAC encoder on this device.")

    init(streamID: UInt32) throws {
        self.streamID = streamID
        guard let pcm = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
              let aac = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000]),
              let converter = AVAudioConverter(from: pcm, to: aac) else { throw Self.unavailable }
        converter.bitRate = 160_000
        audio = converter
        // FLV has no edit list. Account for encoder priming in the AAC packet timeline.
        nextAudioSample = -Int64(converter.primeInfo.leadingFrames)
        compressed = AVAudioCompressedBuffer(format: aac, packetCapacity: 8,
                                             maximumPacketSize: max(2048, converter.maximumOutputPacketSize))
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 1280, height: 720, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard status == noErr, let session else { throw Self.unavailable }
        self.session = session
        let settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: 30,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 60,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2,
            kVTCompressionPropertyKey_AverageBitRate: 4_000_000
        ]
        guard VTSessionSetProperties(session, propertyDictionary: settings as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(session) == noErr else { throw Self.unavailable }
    }

    deinit { VTCompressionSessionInvalidate(session) }

    private final class Result: @unchecked Sendable {
        var sample: CMSampleBuffer?
    }

    func encode(_ frame: BroadcastFrame) throws -> Data {
        let first = start == nil
        let origin = start ?? frame.time
        let time = frame.time - origin
        let result = Result()
        let forceKey: [CFString: Any] = [kVTEncodeFrameOptionKey_ForceKeyFrame: true]
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: frame.video, presentationTimeStamp: time,
            duration: CMTime(value: 1, timescale: 30),
            frameProperties: first ? forceKey as CFDictionary : nil, infoFlagsOut: nil
        ) { status, _, sample in
            if status == noErr { result.sample = sample }
        }
        // Keep only one hardware frame outstanding per network sink. This wait
        // runs on the bounded network queue, never on the render or file queue.
        guard status == noErr, VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: time) == noErr,
              let sample = result.sample, let block = sample.dataBuffer else { throw Self.unavailable }
        let keyframe = (sample.sampleAttachments.first?[.notSync] as? Bool ?? false) == false
        let timestamp = UInt32(truncatingIfNeeded: time.convertScale(1000, method: .default).value)
        var packets = Data()
        if first {
            guard keyframe, let format = sample.formatDescription,
                  let atoms = CMFormatDescriptionGetExtension(format,
                        extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                  let avc = atoms["avcC"] as? Data else { throw Self.unavailable }
            start = origin
            let metadata = AMF0.encode([.string("@setDataFrame"), .string("onMetaData"), .object([
                "width": .number(1280), "height": .number(720), "framerate": .number(30),
                "videocodecid": .number(7), "videodatarate": .number(4000), "audiocodecid": .number(10),
                "audiosamplerate": .number(48_000), "audiodatarate": .number(160), "stereo": .bool(true)
            ])])
            packets.append(RTMPWire.message(metadata, type: 18, channel: 5, stream: streamID))
            packets.append(RTMPWire.message(Data([0x17, 0, 0, 0, 0]) + avc, type: 9, channel: 6, stream: streamID))
            // AudioSpecificConfig for AAC-LC, 48 kHz, stereo.
            packets.append(RTMPWire.message(Data([0xaf, 0, 0x11, 0x90]), type: 8, channel: 4, stream: streamID))
        }
        var video = Data([keyframe ? 0x17 : 0x27, 1, 0, 0, 0])
        video.append(try block.dataBytes())
        packets.append(RTMPWire.message(video, type: 9, channel: 6, stream: streamID, time: timestamp))
        packets.append(try encodeAudio(frame.audio, at: time))
        return packets
    }

    private func encodeAudio(_ pcm: AVAudioPCMBuffer, at time: CMTime) throws -> Data {
        let sample = time.convertScale(48_000, method: .default).value
        // Account for skipped render ticks without accumulating sync drift.
        nextAudioSample += sample - previousEnd
        previousEnd = sample + Int64(pcm.frameLength)
        var error: NSError?
        var supplied = false
        let status = audio.convert(to: compressed, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return pcm
        }
        guard status != .error else { throw error ?? Self.unavailable }
        var packets = Data()
        if let descriptions = compressed.packetDescriptions {
            for index in 0..<Int(compressed.packetCount) {
                defer { nextAudioSample += 1024 }
                guard nextAudioSample + 1024 > 0 else { continue }
                let packet = descriptions[index]
                let data = Data(bytes: compressed.data.advanced(by: Int(packet.mStartOffset)),
                                count: Int(packet.mDataByteSize))
                let ms = UInt32(truncatingIfNeeded: max(0, nextAudioSample) / 48)
                packets.append(RTMPWire.message(Data([0xaf, 1]) + data,
                                                type: 8, channel: 4, stream: streamID, time: ms))
            }
        }
        return packets
    }
}
