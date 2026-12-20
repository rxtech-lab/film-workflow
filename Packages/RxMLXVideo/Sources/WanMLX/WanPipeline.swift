import Foundation
import MLX
import MLXRandom
import MLXVideoProtocol

public struct WanGenerationOptions: Sendable {
    public var prompt: String
    public var negativePrompt: String
    public var width: Int
    public var height: Int
    public var frames: Int
    public var steps: Int
    public var guidance: Double
    public var shift: Double
    public var seed: UInt64
    /// Decode a preview frame every this many steps (0 disables previews).
    public var previewInterval: Int

    public init(prompt: String, negativePrompt: String = "", width: Int = 832, height: Int = 480, frames: Int = 81,
                steps: Int = 50, guidance: Double = 5.0, shift: Double = 5.0, seed: UInt64, previewInterval: Int = 0) {
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.width = width
        self.height = height
        self.frames = frames
        self.steps = steps
        self.guidance = guidance
        self.shift = shift
        self.seed = seed
        self.previewInterval = previewInterval
    }
}

public enum WanEvent: Sendable {
    case stage(MLXVideoStage)
    case step(index: Int, total: Int)
    /// One RGB frame as `[H, W, 3]` uint8 bytes.
    case preview(Data, width: Int, height: Int)
    case memory(active: Int, peak: Int)
}

/// Text-to-video with Wan 2.1 on MLX, following `txt2video.py`: encode the
/// prompt, denoise with classifier-free guidance, decode with the VAE.
///
/// Each stage's weights are released before the next stage loads, so peak
/// memory is set by the largest single stage rather than the sum.
public final class WanPipeline {
    public static let vaeStride = (t: 4, h: 8, w: 8)
    public static let zDim = 16
    public static let textLength = 512

    let directory: URL

    /// `directory` must hold the verified Hugging Face files; nothing is ever
    /// downloaded from here.
    public init(modelDirectory: URL) throws {
        directory = modelDirectory
        for file in Self.requiredFiles where !FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent(file).path) {
            throw WanLoadError.missingTensor(file)
        }
    }

    public static let requiredFiles = [
        "config.json",
        "diffusion_pytorch_model.safetensors",
        "models_t5_umt5-xxl-enc-bf16.pth",
        "Wan2.1_VAE.pth",
        "google/umt5-xxl/tokenizer.json",
    ]

    /// Frames counts the VAE can produce: `4n + 1`.
    public static func isValidFrameCount(_ frames: Int) -> Bool { frames >= 1 && (frames - 1) % 4 == 0 }

    /// Runs the full generation. Returns `[F, H, W, 3]` uint8.
    public func generate(
        _ options: WanGenerationOptions,
        isCancelled: @escaping () -> Bool,
        previewsEnabled: @escaping () -> Bool,
        onEvent: @escaping (WanEvent) -> Void
    ) throws -> MLXArray {
        guard Self.isValidFrameCount(options.frames),
              options.width % 16 == 0, options.height % 16 == 0 else {
            throw WanLoadError.unreadable("unsupported size \(options.width)×\(options.height)×\(options.frames)")
        }
        let reportMemory: MemoryReporter = { active, peak in onEvent(.memory(active: active, peak: peak)) }
        func checkCancelled() throws { if isCancelled() { throw CancellationError() } }

        // 1. Text encoding (T5 streamed from disk).
        onEvent(.stage(.loading))
        let config = try Self.transformerConfig(directory.appendingPathComponent("config.json"))
        let tokenizer = try UnigramTokenizer(contentsOf: directory.appendingPathComponent("google/umt5-xxl/tokenizer.json"))
        try checkCancelled()

        onEvent(.stage(.encodingPrompt))
        let (contextCond, contextUncond) = try autoreleasepool { () throws -> (MLXArray, MLXArray) in
            let checkpoint = try TorchCheckpoint(url: directory.appendingPathComponent("models_t5_umt5-xxl-enc-bf16.pth"))
            let encoder = try T5Encoder(checkpoint: checkpoint)
            var ids: [[Int]] = []
            var masks: [[Int]] = []
            for text in [options.prompt, options.negativePrompt] {
                let (row, mask) = Self.pad(tokenizer.encode(text), padID: tokenizer.padID)
                ids.append(row)
                masks.append(mask)
            }
            let embeddings = try encoder.encode(ids: ids, masks: masks, isCancelled: isCancelled, onMemory: reportMemory)
            let contexts = (0..<2).map { row -> MLXArray in
                let length = masks[row].reduce(0, +)
                var context = embeddings[row, 0 ..< length].asType(.float32)
                if length < Self.textLength {
                    context = concatenated([context, zeros([Self.textLength - length, T5Encoder.dim], dtype: .float32)], axis: 0)
                }
                return context
            }
            eval(contexts)
            return (contexts[0], contexts[1])
        }
        Memory.clearCache()
        MemorySample.report(reportMemory)
        try checkCancelled()

        // 2. Initial noise, seeded as the reference does.
        MLXRandom.seed(options.seed)
        let latentShape = [
            (options.frames - 1) / Self.vaeStride.t + 1,
            options.height / Self.vaeStride.h,
            options.width / Self.vaeStride.w,
            Self.zDim,
        ]
        var x = MLXRandom.normal(latentShape).asType(.bfloat16)
        eval(x)

        // 3. Denoising.
        onEvent(.stage(.loading))
        let vae = try WanVAEDecoder(weights: try loadTorch("Wan2.1_VAE.pth"))
        eval(vae.parameters)
        var latents: MLXArray = try autoreleasepool {
            let transformer = try WanTransformer(
                weights: try loadArrays(url: directory.appendingPathComponent("diffusion_pytorch_model.safetensors")),
                config: config)
            eval(transformer.parameters)
            MemorySample.report(reportMemory)
            try checkCancelled()

            let cond = transformer.embedText(contextCond)
            let uncond = transformer.embedText(contextUncond)
            eval(cond, uncond)

            var scheduler = FlowUniPCScheduler(steps: options.steps, shift: options.shift)
            onEvent(.stage(.generating))
            onEvent(.step(index: 0, total: scheduler.timesteps.count))
            let guidance = Float(options.guidance)
            for (index, t) in scheduler.timesteps.enumerated() {
                try checkCancelled()
                let tValue = MLXArray([Float(t)])
                let noiseCond = transformer(x, t: tValue, context: cond)
                var prediction = noiseCond
                if options.guidance > 1 {
                    let noiseUncond = transformer(x, t: tValue, context: uncond)
                    prediction = noiseUncond + guidance * (noiseCond - noiseUncond)
                }
                x = scheduler.step(prediction, sample: x)
                eval(x)
                onEvent(.step(index: index + 1, total: scheduler.timesteps.count))
                MemorySample.report(reportMemory)

                if options.previewInterval > 0, previewsEnabled(),
                   (index + 1) % options.previewInterval == 0, index + 1 < scheduler.timesteps.count,
                   let predicted = scheduler.predictedSample {
                    let frame = Self.toUInt8(vae.decodeFirstFrame(predicted))
                    eval(frame)
                    onEvent(.preview(frame.asData(access: .copy).data, width: options.width, height: options.height))
                    Memory.clearCache()
                }
            }
            return x
        }
        Memory.clearCache()
        MemorySample.report(reportMemory)

        // 4. Decode.
        onEvent(.stage(.decoding))
        let video = try vae.decode(latents, isCancelled: isCancelled)
        latents = MLXArray(0)
        let frames = Self.toUInt8(video)
        eval(frames)
        MemorySample.report(reportMemory)
        return frames
    }

    // MARK: - Helpers

    private func loadTorch(_ name: String) throws -> [String: MLXArray] {
        let checkpoint = try TorchCheckpoint(url: directory.appendingPathComponent(name))
        var out: [String: MLXArray] = [:]
        for key in checkpoint.keys { out[key] = try checkpoint.array(key) }
        return out
    }

    /// `[-1, 1]` (or `[0, 1]`) floats → uint8, as `save_video` does.
    static func toUInt8(_ video: MLXArray) -> MLXArray {
        let shifted = video.min().item(Float.self) < 0 ? (video + 1) / 2 : video
        return clip(shifted * 255, min: 0, max: 255).asType(.uint8)
    }

    /// Truncates to 512 and pads with `<pad>`, returning ids and mask.
    static func pad(_ ids: [Int], padID: Int) -> ([Int], [Int]) {
        let kept = Array(ids.prefix(textLength))
        let mask = [Int](repeating: 1, count: kept.count) + [Int](repeating: 0, count: textLength - kept.count)
        return (kept + [Int](repeating: padID, count: textLength - kept.count), mask)
    }

    static func transformerConfig(_ url: URL) throws -> WanTransformer.Config {
        guard let data = try? Data(contentsOf: url),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WanLoadError.unreadable("config.json")
        }
        guard (json["model_type"] as? String) == "t2v" else { throw WanLoadError.unreadable("only text-to-video models are supported") }
        var config = WanTransformer.Config.t2v13B
        if let v = json["dim"] as? Int { config.dim = v }
        if let v = json["ffn_dim"] as? Int { config.ffnDim = v }
        if let v = json["num_heads"] as? Int { config.heads = v }
        if let v = json["num_layers"] as? Int { config.layers = v }
        if let v = json["freq_dim"] as? Int { config.freqDim = v }
        if let v = json["in_dim"] as? Int { config.inDim = v }
        if let v = json["out_dim"] as? Int { config.outDim = v }
        if let v = (json["eps"] as? NSNumber)?.floatValue { config.eps = v }
        return config
    }
}
