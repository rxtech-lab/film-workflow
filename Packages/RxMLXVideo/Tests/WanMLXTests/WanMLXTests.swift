import Foundation
import MLX
import Testing
@testable import WanMLX

enum Fixture {
    static func url(_ name: String) -> URL {
        Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")!
    }

    static func json<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: url(name)))
    }

    /// Directory with the Hugging Face Wan2.1-T2V-1.3B files, for tests that
    /// need real weights. Unset → those tests are skipped.
    static var modelDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["WAN_MODEL_DIR"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Reference tensors written by `Scripts/make_parity_fixtures.py`.
    static var parityDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["WAN_PARITY_DIR"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

// MARK: - Scheduler

struct SchedulerCase: Decodable {
    let steps: Int
    let shift: Double
    let dtype: String
    let timesteps: [Int32]
    let sigmas: [Double]
    let final: [Float]
}

struct FlowUniPCSchedulerTests {
    /// Same synthetic loop as the fixture script, against the reference
    /// `FlowUniPCMultistepScheduler` from mlx-examples.
    @Test(arguments: try! Fixture.json("scheduler_cases.json", as: [SchedulerCase].self))
    func matchesReference(_ reference: SchedulerCase) {
        var scheduler = FlowUniPCScheduler(steps: reference.steps, shift: reference.shift)
        #expect(scheduler.timesteps == reference.timesteps)
        #expect(scheduler.sigmas.count == reference.sigmas.count)
        for (a, b) in zip(scheduler.sigmas, reference.sigmas) { #expect(abs(a - b) < 1e-6) }

        let dtype: DType = reference.dtype == "bfloat16" ? .bfloat16 : .float32
        var x = (MLXArray(0 ..< 24).asType(.float32).reshaped([2, 3, 4]) / 12 - 1).asType(dtype)
        for index in scheduler.timesteps.indices {
            let output = (0.3 * x.asType(.float32) + Float(0.1 * cos(Double(index))) - 0.2).asType(dtype)
            x = scheduler.step(output, sample: x)
            eval(x)
        }
        #expect(x.dtype == dtype)
        let values = x.asType(.float32).asArray(Float.self)
        // bf16 accumulates rounding differently in a few places (the
        // reference rounds rho to the sample dtype); allow one bf16 ulp.
        let tolerance: Float = dtype == .bfloat16 ? 2e-2 : 1e-4
        for (a, b) in zip(values, reference.final) {
            #expect(abs(a - b) <= tolerance * max(1, abs(b)), "got \(a), expected \(b)")
        }
    }

    @Test func endsAtZeroNoise() {
        let scheduler = FlowUniPCScheduler(steps: 30, shift: 5)
        #expect(scheduler.timesteps.count == 30)
        #expect(scheduler.sigmas.last == 0)
        #expect(scheduler.timesteps.first == 999)
        #expect(zip(scheduler.timesteps, scheduler.timesteps.dropFirst()).allSatisfy { $0 > $1 })
    }
}

// MARK: - Checkpoint

struct ExpectedTensor: Decodable {
    let shape: [Int]
    let values: [Float]
}

struct TorchCheckpointTests {
    @Test func readsEveryLayoutTorchSaves() throws {
        let checkpoint = try TorchCheckpoint(url: Fixture.url("small_checkpoint.pth"))
        let expected = try Fixture.json("small_checkpoint.json", as: [String: ExpectedTensor].self)
        #expect(Set(checkpoint.keys) == Set(expected.keys))
        for (key, tensor) in expected {
            let array = try checkpoint.array(key)
            #expect(array.shape == tensor.shape, "\(key)")
            let values = array.asType(.float32).asArray(Float.self)
            #expect(values.count == tensor.values.count, "\(key)")
            for (a, b) in zip(values, tensor.values) { #expect(a == b, "\(key): \(a) != \(b)") }
        }
        #expect(try checkpoint.array("bf16.weight").dtype == .bfloat16)
        #expect(try checkpoint.array("half.weight").dtype == .float16)
    }

    @Test func gathersEmbeddingRows() throws {
        let checkpoint = try TorchCheckpoint(url: Fixture.url("small_checkpoint.pth"))
        let expected = try Fixture.json("small_checkpoint.json", as: [String: ExpectedTensor].self)["embedding.weight"]!
        let rows = try checkpoint.rows("embedding.weight", [7, 0, 7, 3])
        #expect(rows.shape == [4, 4])
        let values = rows.asArray(Float.self)
        for (out, row) in [7, 0, 7, 3].enumerated() {
            #expect(Array(values[out * 4 ..< out * 4 + 4]) == Array(expected.values[row * 4 ..< row * 4 + 4]))
        }
    }

    @Test func rejectsMissingKeysAndNonZipFiles() throws {
        let checkpoint = try TorchCheckpoint(url: Fixture.url("small_checkpoint.pth"))
        #expect(throws: WanLoadError.self) { try checkpoint.array("nope") }
        #expect(throws: (any Error).self) { try TorchCheckpoint(url: Fixture.url("scheduler_cases.json")) }
    }
}

// MARK: - Tokenizer

struct TokenizerCase: Decodable {
    let text: String
    let ids: [Int]
}

struct UnigramTokenizerTests {
    /// Ids from Hugging Face `tokenizers` 0.23 on the pinned tokenizer.json.
    @Test(.enabled(if: Fixture.modelDirectory != nil, "set WAN_MODEL_DIR to the model files"))
    func matchesHuggingFaceTokenizers() throws {
        let tokenizer = try UnigramTokenizer(
            contentsOf: Fixture.modelDirectory!.appendingPathComponent("google/umt5-xxl/tokenizer.json"))
        #expect(tokenizer.padID == 0)
        #expect(tokenizer.eosID == 1)
        for reference in try Fixture.json("tokenizer_cases.json", as: [TokenizerCase].self) {
            let ids = tokenizer.encode(reference.text)
            #expect(ids == reference.ids, "\(reference.text.prefix(60))")
        }
    }
}

// MARK: - Pipeline helpers

struct WanPipelineHelperTests {
    @Test func padsAndTruncatesToTextLength() {
        let (ids, mask) = WanPipeline.pad([5, 6, 1], padID: 0)
        #expect(ids.count == 512 && mask.count == 512)
        #expect(Array(ids.prefix(4)) == [5, 6, 1, 0])
        #expect(mask.reduce(0, +) == 3)

        let (long, longMask) = WanPipeline.pad(Array(repeating: 9, count: 700), padID: 0)
        #expect(long.count == 512 && longMask.allSatisfy { $0 == 1 })
    }

    @Test func frameCountsFollowTheVAEStride() {
        #expect([1, 17, 33, 49, 81].allSatisfy(WanPipeline.isValidFrameCount))
        #expect(![0, 2, 16, 80].contains(where: WanPipeline.isValidFrameCount))
    }

    @Test func convertsVideoRangeToBytes() {
        let video = MLXArray([-1, 0, 1, 2] as [Float]).reshaped([1, 1, 1, 4])
        #expect(WanPipeline.toUInt8(video).asArray(UInt8.self) == [0, 127, 255, 255])
    }

    @Test func refusesMissingModelFiles() {
        #expect(throws: WanLoadError.self) {
            try WanPipeline(modelDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        }
    }
}
