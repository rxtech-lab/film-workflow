import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension BlenderScene {
    nonisolated func presentationTime(sample index: Int) -> CMTime {
        CMTime(value: Int64(index) * Int64(step) * Int64(fpsDenominator),
               timescale: CMTimeScale(fpsNumerator))
    }
}

/// Checks the full sequence before writing, then independently decodes the movie before publication.
nonisolated struct BlenderMovieEncoder {
    let directory: URL
    let scene: BlenderScene
    let transparent: Bool

    func frameURL(_ number: Int) -> URL { directory.appendingPathComponent("frame-\(number).png") }

    /// Avoid decoding 4K/8K PNGs on the UI thread. Atomic, alternating previews
    /// also bound disk use when the progress sheet stays open for a long render.
    func previewURL(_ number: Int) -> URL? {
        guard number > 0 else { return nil }
        guard max(scene.width, scene.height) > 1024 else { return frameURL(number) }
        let url = directory.appendingPathComponent("preview-\(number % 2).jpg")
        return try? autoreleasepool {
            try saveThumbnail(frame: number, size: 1024, to: url)
            return url
        }
    }
    private var output: URL { directory.appendingPathComponent("render.mov") }
    private var thumbnail: URL { directory.appendingPathComponent("thumbnail.jpg") }
    private var dimensions: CVImageSize { CVImageSize(width: scene.width, height: scene.height) }
    private var attributes: CVPixelBufferCreationAttributes {
        .init(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA), size: dimensions)
    }

    func time(_ index: Int) -> CMTime {
        scene.presentationTime(sample: index)
    }

    func encode(progress: @Sendable (BlenderRenderProgress) -> Void) async throws -> BlenderRenderResult {
        try scene.validate()
        let count = scene.frameCount
        var lastStage = ""
        var lastUpdate = ContinuousClock.now
        func report(_ stage: String, _ fraction: Double) {
            let now = ContinuousClock.now
            guard stage != lastStage || fraction >= 1 || now - lastUpdate >= .milliseconds(100) else { return }
            lastStage = stage
            lastUpdate = now
            // The last frame was already delivered by the renderer.
            progress(.init(frame: count, total: count, stage: stage, previewURL: nil, fraction: fraction))
        }
        for number in 1...count {
            try Task.checkCancellation()
            try autoreleasepool {
                _ = try image(number)
                if number == 1 { try saveThumbnail(frame: 1, size: 512, to: thumbnail) }
            }
            report("Checking frames", 0.85 + 0.05 * Double(number) / Double(count))
        }
        try await write { report("Encoding", 0.90 + 0.07 * Double($0) / Double(count)) }
        let decoded = try await validate { report("Verifying movie", 0.97 + 0.03 * Double($0) / Double(count)) }
        try Task.checkCancellation()
        return .init(scene: scene, frameCount: decoded, movieURL: output, thumbnailURL: thumbnail)
    }

    private func image(_ number: Int) throws -> CGImage {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(frameURL(number) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == scene.width, image.height == scene.height,
              !transparent || [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo) else {
            let frame = scene.first + (number - 1) * scene.step
            throw BlenderFailure("3D frame \(frame) is missing, incomplete or has the wrong dimensions or alpha.")
        }
        return image
    }

    private func saveThumbnail(frame: Int, size: Int, to url: URL) throws {
        let options: [CFString: Any] = [kCGImageSourceThumbnailMaxPixelSize: size,
                                       kCGImageSourceCreateThumbnailFromImageAlways: true]
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithURL(frameURL(frame) as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw BlenderFailure("Could not create the 3D film thumbnail.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw BlenderFailure("Could not save the 3D film thumbnail.") }
        try (data as Data).write(to: url, options: .atomic)
    }

    private func pixels(_ number: Int, pool: CVMutablePixelBuffer.Pool? = nil) throws -> CVReadOnlyPixelBuffer {
        let image = try image(number)
        var buffer = try pool?.makeMutablePixelBuffer() ?? CVMutablePixelBuffer(attributes)
        try buffer.accessUnsafeMutableRawPlaneBytes { planes in
            let plane = planes[0]
            let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: plane.bytes.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: plane.properties.bytesPerRow,
                                          space: space, bitmapInfo: info) else {
                throw BlenderFailure("Cannot allocate a 3D video frame.")
            }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return CVReadOnlyPixelBuffer(buffer)
    }

    private func write(report: (Int) -> Void) async throws {
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let codec: AVVideoCodecType = transparent ? .proRes4444 : .proRes422
        let settings: [String: Any] = [
            AVVideoCodecKey: codec, AVVideoWidthKey: scene.width, AVVideoHeightKey: scene.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        writer.movieTimeScale = time(1).timescale
        input.mediaTimeScale = writer.movieTimeScale
        guard writer.canAdd(input) else { throw BlenderFailure("ProRes encoding is unavailable for this resolution.") }
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        for index in 0..<scene.frameCount {
            try Task.checkCancellation()
            let buffer = try autoreleasepool { try pixels(index + 1, pool: receiver.pixelBufferPool) }
            try await receiver.append(buffer, with: time(index))
            report(index + 1)
        }
        receiver.finish()
        writer.endSession(atSourceTime: time(scene.frameCount))
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? BlenderFailure("ProRes encoding failed. Check free disk space and try again.")
        }
    }

    private func validate(report: (Int) -> Void) async throws -> Int {
        let asset = AVURLAsset(url: output, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let codec = transparent ? kCMVideoCodecType_AppleProRes4444 : kCMVideoCodecType_AppleProRes422
        guard tracks.count == 1, let track = tracks.first,
              let format = try await track.load(.formatDescriptions).first,
              CMFormatDescriptionGetMediaSubType(format) == codec,
              try await track.load(.naturalSize) == CGSize(width: scene.width, height: scene.height),
              try await asset.load(.duration) == time(scene.frameCount) else {
            throw BlenderFailure("The movie's codec, dimensions or duration do not match the selected scene.")
        }
        if transparent, !(try await track.load(.mediaCharacteristics)).contains(.containsAlphaChannel) {
            throw BlenderFailure("The ProRes 4444 movie has no alpha channel.")
        }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        guard reader.canAdd(output) else { throw BlenderFailure("Cannot decode the rendered ProRes movie.") }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        var index = 0
        while let sample = try await provider.next() {
            try Task.checkCancellation()
            // Decoded BGRA samples can have no explicit duration. All sample
            // boundaries, including the movie's end, are independently checked.
            guard index < scene.frameCount, sample.presentationTimeStamp == time(index),
                  (!sample.duration.isValid || sample.duration == time(1)),
                  let frame = CMReadySampleBuffer<CVReadOnlyPixelBuffer>(sample)?.content,
                  frame.size == dimensions else {
                throw BlenderFailure("The movie contains an invalid frame or timestamp at image \(index + 1).")
            }
            if index == 0 || index == scene.frameCount / 2 || index == scene.frameCount - 1 {
                try autoreleasepool { try compare(frame, to: pixels(index + 1)) }
            }
            index += 1
            report(index)
        }
        guard reader.status == .completed, index == scene.frameCount else {
            throw reader.error ?? BlenderFailure("Decoded \(index) of \(scene.frameCount) expected 3D frames.")
        }
        return index
    }

    /// Compare premultiplied RGB on black and white against the source PNG. Allow for
    /// ProRes quantization and 4:2:2 chroma subsampling at high-contrast edges.
    private func compare(_ actual: CVReadOnlyPixelBuffer, to expected: CVReadOnlyPixelBuffer) throws {
        var error = 0
        var samples = 0
        try expected.accessUnsafeRawPlaneBytes { reference in
            try actual.accessUnsafeRawPlaneBytes { result in
                for y in stride(from: 0, to: scene.height, by: max(1, scene.height / 100)) {
                    for x in stride(from: 0, to: scene.width, by: max(1, scene.width / 100)) {
                        let i = y * reference[0].properties.bytesPerRow + x * 4
                        let j = y * result[0].properties.bytesPerRow + x * 4
                        let a = reference[0].bytes
                        let b = result[0].bytes
                        let alphaDelta = Int(a[i + 3]) - Int(b[j + 3])
                        guard abs(alphaDelta) <= 2 else {
                            throw BlenderFailure("The rendered movie did not preserve the 3D frame's alpha.")
                        }
                        for c in 0..<3 {
                            let delta = Int(a[i + c]) - Int(b[j + c])
                            error += max(abs(delta), abs(delta - alphaDelta))
                            samples += 1
                        }
                    }
                }
            }
        }
        guard error < samples * 12 else {
            throw BlenderFailure("The movie's colors differ from the reference 3D render.")
        }
    }
}
