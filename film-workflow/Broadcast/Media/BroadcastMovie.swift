@preconcurrency import AVFoundation
import CoreImage

/// A prepared video, including the opening frames, shared by all instances of
/// this file. Request BGRA explicitly so ProRes 4444 graphics retain alpha.
nonisolated final class BroadcastMovie: @unchecked Sendable {
    typealias Frame = (time: Double, image: CIImage)
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let transform: CGAffineTransform
    let duration: Double
    private(set) var head: [Frame] = []
    private(set) var fullyPrepared = false

    init(url: URL, animation: Bool = false) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecordingError.message("This file has no video track.")
        }
        self.asset = asset
        self.track = track
        let size = try await track.load(.naturalSize)
        transform = Self.imageTransform(try await track.load(.preferredTransform), size: size)
        duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw RecordingError.message("Invalid video duration.") }
        // Prepare short name graphics in full. Reopening an AVAssetReader
        // at Take can otherwise take longer than the entire entrance.
        let bytesPerFrame = max(1, size.width * size.height * 4)
        let capacity = animation ? max(4, Int(min(120, 32 * 1024 * 1024 / bytesPerFrame))) : 4
        let reader = try Reader(self)
        while head.count < capacity {
            try Task.checkCancellation()
            guard let frame = try reader.next() else {
                fullyPrepared = true
                break
            }
            head.append(frame)
        }
        guard !head.isEmpty else { throw RecordingError.message("Cannot decode this video.") }
    }

    /// Track coordinates run downward. Convert the rotation and mirroring to
    /// Core Image's upward Y axis, then place the oriented image at the origin.
    static func imageTransform(_ track: CGAffineTransform, size: CGSize) -> CGAffineTransform {
        var transform = CGAffineTransform(a: track.a, b: -track.b, c: -track.c, d: track.d, tx: 0, ty: 0)
        let bounds = CGRect(origin: .zero, size: size).applying(transform)
        transform.tx = -bounds.minX
        transform.ty = -bounds.minY
        return transform
    }

    final class Reader {
        private let reader: AVAssetReader
        private let output: AVAssetReaderTrackOutput
        private let transform: CGAffineTransform
        private var origin: CMTime?

        init(_ movie: BroadcastMovie) throws {
            reader = try AVAssetReader(asset: movie.asset)
            transform = movie.transform
            output = AVAssetReaderTrackOutput(track: movie.track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw RecordingError.message("Unsupported video format.") }
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? RecordingError.message("Cannot open video.") }
        }

        func next() throws -> Frame? {
            guard let sample = output.copyNextSampleBuffer(), let buffer = CMSampleBufferGetImageBuffer(sample) else {
                if let error = reader.error { throw error }
                return nil
            }
            let pts = sample.presentationTimeStamp
            if origin == nil { origin = pts }
            return ((pts - origin!).seconds, CIImage(cvPixelBuffer: buffer).transformed(by: transform))
        }
    }
}

/// An independent playhead per layer. Decode ahead off the render queue.
/// At most one decode request and a few frames are retained. On a late
/// callback skip to the requested presentation time instead of slowing down.
nonisolated final class BroadcastPlayhead: @unchecked Sendable {
    private let movie: BroadcastMovie
    private let queue = DispatchQueue(label: "rx.broadcast.decode", qos: .userInitiated)
    private let failed: @Sendable (String) -> Void
    private let lock = NSLock()
    private var frames: [BroadcastMovie.Frame] = []
    private var decoding = false
    private var finished = false
    private var lastTime = 0.0
    private var generation = 0
    // Decode queue only.
    private var reader: BroadcastMovie.Reader?
    private var readerGeneration = -1

    init(_ movie: BroadcastMovie, failed: @escaping @Sendable (String) -> Void) {
        self.movie = movie
        self.failed = failed
    }

    func image(at elapsed: Double, looping: Bool) -> CIImage {
        let t = looping ? (elapsed + 0.000_01).truncatingRemainder(dividingBy: movie.duration) : elapsed + 0.000_01
        let prepared = movie.head.last { $0.time <= t } ?? movie.head[0]
        if movie.fullyPrepared { return prepared.image }
        return lock.withLock {
            if t < lastTime {
                generation += 1
                frames.removeAll()
                finished = false
            }
            lastTime = t
            while frames.count > 1, frames[1].time <= t { frames.removeFirst() }
            if !decoding && !finished && frames.count < 4 {
                decoding = true
                let request = generation
                queue.async { [weak self] in self?.fill(request) }
            }
            // A decoder catching up to already displayed frames must not
            // rewind the graphic back to its first transparent frame.
            if let frame = frames.first, frame.time >= prepared.time, frame.time <= t { return frame.image }
            return prepared.image
        }
    }

    private func fill(_ request: Int) {
        defer { lock.withLock { decoding = false } }
        do {
            if readerGeneration != request {
                reader = try BroadcastMovie.Reader(movie)
                readerGeneration = request
            }
            while lock.withLock({ generation == request && frames.count < 4 }) {
                guard let frame = try reader?.next() else {
                    lock.withLock { if generation == request { finished = true } }
                    return
                }
                lock.withLock {
                    guard generation == request else { return }
                    if frame.time <= lastTime { frames.removeAll() }
                    frames.append(frame)
                }
            }
        } catch {
            lock.withLock { finished = true }
            failed(error.localizedDescription)
        }
    }
}
