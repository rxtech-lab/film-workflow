import Foundation
import MLX
import MLXRandom
import Testing
@testable import WanMLX

/// Compares the Swift port with the reference MLX Python pipeline
/// (mlx-examples video/wan2.1 @ 796f5b5) on the real checkpoints.
///
/// Needs `WAN_MODEL_DIR` (the Hugging Face files) and `WAN_PARITY_DIR`
/// (holding `parity.safetensors` from `Scripts/make_parity_fixtures.py`).
/// Both are large, so these tests are skipped by default.
@Suite(.serialized, .enabled(if: Fixture.modelDirectory != nil && Fixture.parityDirectory != nil,
                             "set WAN_MODEL_DIR and WAN_PARITY_DIR"))
struct ReferenceParityTests {
    static let prompt = "A red fox trotting through fresh snow in a pine forest, cinematic lighting"
    static let negative = "Text, watermarks, blurry image, JPEG artifacts"

    var model: URL { Fixture.modelDirectory! }
    func reference() throws -> [String: MLXArray] {
        try loadArrays(url: Fixture.parityDirectory!.appendingPathComponent("parity.safetensors"))
    }

    /// ‖a − b‖ / ‖b‖ in float32.
    static func relativeError(_ a: MLXArray, _ b: MLXArray) -> Float {
        let a = a.asType(.float32), b = b.asType(.float32)
        return (sqrt(sum(square(a - b))) / sqrt(sum(square(b)))).item(Float.self)
    }

    @Test func noiseMatchesBitForBit() throws {
        MLXRandom.seed(42)
        let x = MLXRandom.normal([2, 30, 52, 16]).asType(.bfloat16)
        #expect(allClose(x, try reference()["x_T"]!, rtol: 0, atol: 0).item(Bool.self))
    }

    @Test func textEncoderMatches() throws {
        let ref = try reference()
        let tokenizer = try UnigramTokenizer(contentsOf: model.appendingPathComponent("google/umt5-xxl/tokenizer.json"))
        let encoder = try T5Encoder(checkpoint: TorchCheckpoint(url: model.appendingPathComponent("models_t5_umt5-xxl-enc-bf16.pth")))
        var ids: [[Int]] = [], masks: [[Int]] = []
        for text in [Self.prompt, Self.negative] {
            let (row, mask) = WanPipeline.pad(tokenizer.encode(text), padID: tokenizer.padID)
            ids.append(row); masks.append(mask)
        }
        let out = try encoder.encode(ids: ids, masks: masks, isCancelled: { false }, onMemory: nil)
        for (row, key) in ["context_p", "context_n"].enumerated() {
            let length = masks[row].reduce(0, +)
            let expected = ref[key]![0 ..< length]
            let error = Self.relativeError(out[row, 0 ..< length], expected)
            print("T5 \(key) relative error \(error)")
            #expect(error < 1e-3)
        }
    }

    @Test func transformerMatches() throws {
        let ref = try reference()
        let transformer = try WanTransformer(
            weights: loadArrays(url: model.appendingPathComponent("diffusion_pytorch_model.safetensors")))
        let out = transformer(ref["x_T"]!, t: MLXArray([Float(999)]), context: transformer.embedText(ref["context_p"]!))
        let error = Self.relativeError(out, ref["flow_out"]!)
        print("DiT relative error \(error)")
        #expect(out.shape == ref["flow_out"]!.shape)
        #expect(error < 0.01)
    }

    @Test func vaeMatches() throws {
        let ref = try reference()
        let checkpoint = try TorchCheckpoint(url: model.appendingPathComponent("Wan2.1_VAE.pth"))
        var weights: [String: MLXArray] = [:]
        for key in checkpoint.keys { weights[key] = try checkpoint.array(key) }
        let vae = try WanVAEDecoder(weights: weights)
        let video = try vae.decode(ref["vae_latents"]!)
        let error = Self.relativeError(video, ref["vae_video"]!)
        print("VAE relative error \(error)")
        #expect(video.shape == ref["vae_video"]!.shape)
        #expect(error < 0.01)
    }

    /// One decode chunk at the shipped 832×480 size must fit a 16 GB Mac
    /// alongside the system (the DiT is released before decoding).
    @Test func vaeDecodeMemoryAt480p() throws {
        let checkpoint = try TorchCheckpoint(url: model.appendingPathComponent("Wan2.1_VAE.pth"))
        var weights: [String: MLXArray] = [:]
        for key in checkpoint.keys { weights[key] = try checkpoint.array(key) }
        let vae = try WanVAEDecoder(weights: weights)
        eval(vae.parameters)
        MLXRandom.seed(3)
        let latents = MLXRandom.normal([2, 60, 104, 16])
        eval(latents)
        Memory.cacheLimit = 0
        Memory.clearCache()
        let base = Memory.activeMemory
        Memory.peakMemory = 0
        let preview = vae.decodeFirstFrame(latents)
        eval(preview)
        let previewPeak = Memory.peakMemory - base
        Memory.clearCache()
        Memory.peakMemory = 0
        let video = try vae.decode(latents)
        eval(video)
        let decodePeak = Memory.peakMemory - base
        print("VAE 832×480: preview peak \(previewPeak >> 20) MB, decode peak \(decodePeak >> 20) MB")
        #expect(video.shape == [5, 480, 832, 3])
        #expect(decodePeak < 10_500 << 20)
        #expect(previewPeak < 3_500 << 20)
    }

    @Test func fullGenerationMatches() throws {
        let ref = try reference()
        let pipeline = try WanPipeline(modelDirectory: model)
        var steps = 0
        let frames = try pipeline.generate(
            WanGenerationOptions(prompt: Self.prompt, negativePrompt: Self.negative, width: 416, height: 240,
                                 frames: 5, steps: 6, seed: 42),
            isCancelled: { false }, previewsEnabled: { false },
            onEvent: { if case .step = $0 { steps += 1 } })
        let expected = ref["gen_video_u8"]!
        #expect(frames.shape == expected.shape)
        #expect(steps == 7) // the initial 0/6 plus six steps
        let meanAbs = abs(frames.asType(.float32) - expected.asType(.float32)).mean().item(Float.self)
        print("Full generation mean |Δ| = \(meanAbs) / 255")
        #expect(meanAbs < 1)
    }
}
