import Foundation

/// Everything the worker needs for one render, written by Film Studio to a
/// JSON file in the job directory and passed with `--request`.
public struct MLXVideoRequest: Codable, Equatable, Sendable {
    public var jobID: String
    /// `t2v-1.3B` and so on: the pipeline configuration to build.
    public var modelName: String
    /// Verified install directory. The worker loads nothing from elsewhere.
    public var modelDirectory: String
    public var prompt: String
    public var negativePrompt: String
    public var width: Int
    public var height: Int
    public var frames: Int
    public var steps: Int
    public var guidance: Double
    public var shift: Double
    public var seed: UInt64
    /// Where frames and previews are written. Deleted by the app afterwards.
    public var outputDirectory: String
    public var previewsEnabled: Bool
    /// Disables MLX's buffer cache: lower peak memory, somewhat slower.
    public var disableCache: Bool
    /// The worker exits as soon as this process disappears.
    public var parentPID: Int32

    /// The default from the reference `txt2video.py`.
    public static let defaultNegativePrompt = "Text, watermarks, blurry image, JPEG artifacts"

    public init(jobID: String, modelName: String, modelDirectory: String, prompt: String,
                negativePrompt: String = "", width: Int, height: Int, frames: Int, steps: Int,
                guidance: Double = 5.0, shift: Double = 5.0, seed: UInt64, outputDirectory: String,
                previewsEnabled: Bool = true, disableCache: Bool = true, parentPID: Int32) {
        self.jobID = jobID
        self.modelName = modelName
        self.modelDirectory = modelDirectory
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.width = width
        self.height = height
        self.frames = frames
        self.steps = steps
        self.guidance = guidance
        self.shift = shift
        self.seed = seed
        self.outputDirectory = outputDirectory
        self.previewsEnabled = previewsEnabled
        self.disableCache = disableCache
        self.parentPID = parentPID
    }
}

/// Stage names shared by the worker and the app's status text.
public enum MLXVideoStage: String, Codable, Sendable, CaseIterable {
    case preparing
    case loading
    case encodingPrompt
    case generating
    case decoding
    case writing
}

/// One line on the worker's stdout.
public enum MLXVideoEvent: Codable, Equatable, Sendable {
    case stage(MLXVideoStage)
    case step(index: Int, total: Int)
    /// Raw RGB24 frame, `width × height × 3` bytes.
    case preview(path: String, width: Int, height: Int)
    /// Raw RGB24 frames, `count × height × width × 3` bytes, frame-major.
    case frames(path: String, count: Int, width: Int, height: Int, fps: Int)
    case memory(activeBytes: Int64, peakBytes: Int64)
    case failed(message: String)
    case finished

    private enum CodingKeys: String, CodingKey {
        case type, stage, index, total, path, width, height, count, fps, activeBytes, peakBytes, message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "stage": self = .stage(try c.decode(MLXVideoStage.self, forKey: .stage))
        case "step": self = .step(index: try c.decode(Int.self, forKey: .index), total: try c.decode(Int.self, forKey: .total))
        case "preview":
            self = .preview(path: try c.decode(String.self, forKey: .path),
                            width: try c.decode(Int.self, forKey: .width), height: try c.decode(Int.self, forKey: .height))
        case "frames":
            self = .frames(path: try c.decode(String.self, forKey: .path), count: try c.decode(Int.self, forKey: .count),
                           width: try c.decode(Int.self, forKey: .width), height: try c.decode(Int.self, forKey: .height),
                           fps: try c.decode(Int.self, forKey: .fps))
        case "memory":
            self = .memory(activeBytes: try c.decode(Int64.self, forKey: .activeBytes),
                           peakBytes: try c.decode(Int64.self, forKey: .peakBytes))
        case "failed": self = .failed(message: try c.decode(String.self, forKey: .message))
        case "finished": self = .finished
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown event \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .stage(let stage):
            try c.encode("stage", forKey: .type); try c.encode(stage, forKey: .stage)
        case .step(let index, let total):
            try c.encode("step", forKey: .type); try c.encode(index, forKey: .index); try c.encode(total, forKey: .total)
        case .preview(let path, let width, let height):
            try c.encode("preview", forKey: .type); try c.encode(path, forKey: .path)
            try c.encode(width, forKey: .width); try c.encode(height, forKey: .height)
        case .frames(let path, let count, let width, let height, let fps):
            try c.encode("frames", forKey: .type); try c.encode(path, forKey: .path); try c.encode(count, forKey: .count)
            try c.encode(width, forKey: .width); try c.encode(height, forKey: .height); try c.encode(fps, forKey: .fps)
        case .memory(let active, let peak):
            try c.encode("memory", forKey: .type); try c.encode(active, forKey: .activeBytes); try c.encode(peak, forKey: .peakBytes)
        case .failed(let message):
            try c.encode("failed", forKey: .type); try c.encode(message, forKey: .message)
        case .finished:
            try c.encode("finished", forKey: .type)
        }
    }

    /// One compact JSON line, newline-terminated.
    public func line() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = (try? encoder.encode(self)) ?? Data()
        data.append(0x0A)
        return data
    }
}

/// Lines the app writes to the worker's stdin.
public enum MLXVideoCommand: String, Codable, Sendable {
    /// Stop decoding previews, e.g. under memory pressure.
    case disablePreviews
    case enablePreviews
    /// Finish the current step, release memory and exit without output.
    case cancel
}

/// Splits a byte stream into complete lines, keeping a partial tail.
public struct JSONLineBuffer: Sendable {
    private var pending = Data()
    public init() {}

    public mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var lines: [Data] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            if !line.isEmpty { lines.append(Data(line)) }
            pending.removeSubrange(pending.startIndex...newline)
        }
        return lines
    }
}

public enum MLXVideoWorkerInfo {
    /// Must match `LocalVideoModelCatalog.runtimeVersion` in the app.
    public static let runtimeVersion = "wan2.1-mlx-swift-796f5b5/mlx-swift-0.33.1"
    /// Exit code for a render stopped by `cancel` or SIGTERM.
    public static let cancelledExitCode: Int32 = 75
}
