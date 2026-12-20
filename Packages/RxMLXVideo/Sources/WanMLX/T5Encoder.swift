import Foundation
import MLX

/// UMT5-XXL encoder (24 layers, 4096 wide, 64 heads, per-layer relative
/// position bias, gated-GELU FFN), ported from `wan/t5.py`.
///
/// Unlike the reference, which loads the whole 11 GB checkpoint, layers are
/// read from the memory-mapped file one at a time and released after use,
/// and only the embedding rows for the prompt's tokens are loaded. Like the
/// reference, each layer is upcast to float32 (lossless for bf16 weights) and
/// run in float32; only one layer is upcast at a time (~0.8 GB).
struct T5Encoder {
    static let layers = 24
    static let heads = 64
    static let dim = 4096
    static let buckets = 32
    static let maxDistance = 128
    static let textLength = 512

    let checkpoint: TorchCheckpoint
    /// Checkpoint keys after the reference's `sanitize` (`model.` prefix
    /// dropped, `ffn.gate.0` → `ffn.gate`), mapped back to the stored names.
    private let keyMap: [String: String]

    init(checkpoint: TorchCheckpoint) throws {
        self.checkpoint = checkpoint
        var map: [String: String] = [:]
        for key in checkpoint.keys {
            var name = key
            if name.hasPrefix("model.") { name.removeFirst(6) }
            if name.contains("ffn.gate.1") || name.contains("dropout") { continue }
            name = name.replacingOccurrences(of: "ffn.gate.0.", with: "ffn.gate.")
            map[name] = key
        }
        keyMap = map
        // Fail before any work if the checkpoint is not the expected encoder.
        for key in ["token_embedding.weight", "norm.weight", "blocks.23.ffn.fc2.weight", "blocks.0.pos_embedding.embedding.weight"]
        where map[key] == nil {
            throw WanLoadError.missingTensor(key)
        }
    }

    private func load(_ name: String) throws -> MLXArray {
        guard let key = keyMap[name] else { throw WanLoadError.missingTensor(name) }
        return try checkpoint.array(key).asType(.float32)
    }

    /// Encodes a batch of token-id rows (each already padded to 512) with
    /// their masks. Returns `[B, 512, 4096]`.
    func encode(ids: [[Int]], masks: [[Int]], isCancelled: () -> Bool, onMemory: MemoryReporter?) throws -> MLXArray {
        let batch = ids.count
        let length = ids[0].count
        guard let embeddingKey = keyMap["token_embedding.weight"] else { throw WanLoadError.missingTensor("token_embedding.weight") }
        var x = try checkpoint.rows(embeddingKey, ids.flatMap { $0 }).asType(.float32).reshaped([batch, length, Self.dim])
        let mask = MLXArray(masks.flatMap { $0.map(Int32.init) }, [batch, 1, 1, length])
        let buckets = Self.relativeBuckets(length: length)
        eval(x)

        for layer in 0..<Self.layers {
            if isCancelled() { throw CancellationError() }
            let p = "blocks.\(layer)."
            // Per-layer relative position bias: [1, heads, L, L].
            let posTable = try load(p + "pos_embedding.embedding.weight")
            let posBias = posTable[buckets].transposed(2, 0, 1).expandedDimensions(axis: 0)

            let norm1 = try load(p + "norm1.weight")
            let q = try load(p + "attn.q.weight"), k = try load(p + "attn.k.weight")
            let v = try load(p + "attn.v.weight"), o = try load(p + "attn.o.weight")
            let norm2 = try load(p + "norm2.weight")
            let gate = try load(p + "ffn.gate.weight"), fc1 = try load(p + "ffn.fc1.weight"), fc2 = try load(p + "ffn.fc2.weight")

            let h = rmsNorm(x, weight: norm1, eps: 1e-6)
            x = x + attention(h, q: q, k: k, v: v, o: o, mask: mask, positionBias: posBias)
            let f = rmsNorm(x, weight: norm2, eps: 1e-6)
            x = x + matmul(matmul(f, fc1.T) * geluTanh(matmul(f, gate.T)), fc2.T)
            eval(x)
            // Release this layer's weights before reading the next.
            Memory.clearCache()
            MemorySample.report(onMemory)
        }
        let finalNorm = try load("norm.weight")
        x = rmsNorm(x, weight: finalNorm, eps: 1e-6)
        eval(x)
        return x
    }

    private func attention(_ x: MLXArray, q: MLXArray, k: MLXArray, v: MLXArray, o: MLXArray,
                           mask: MLXArray, positionBias: MLXArray) -> MLXArray {
        let b = x.dim(0), s = x.dim(1)
        let n = Self.heads, c = Self.dim / Self.heads
        let qh = matmul(x, q.T).reshaped([b, s, n, c]).transposed(0, 2, 1, 3)
        let kh = matmul(x, k.T).reshaped([b, s, n, c]).transposed(0, 2, 1, 3)
        let vh = matmul(x, v.T).reshaped([b, s, n, c]).transposed(0, 2, 1, 3)
        var bias = zeros([b, n, s, s], dtype: x.dtype) + positionBias
        bias = which(mask .== 0, MLXArray(Float(-1e9)).asType(bias.dtype), bias)
        // T5 does not scale by 1/sqrt(d).
        let out = scaledDotProductAttention(queries: qh, keys: kh, values: vh, scale: 1.0, mask: bias)
        return matmul(out.transposed(0, 2, 1, 3).reshaped([b, s, n * c]), o.T)
    }

    /// Bidirectional T5 relative-position buckets for an `L × L` grid.
    static func relativeBuckets(length: Int) -> MLXArray {
        let half = buckets / 2
        let maxExact = half / 2
        let scale = Float(half - maxExact) / Float(log(Double(maxDistance) / Double(maxExact)))
        var table = [Int32](repeating: 0, count: length * length)
        for query in 0..<length {
            for key in 0..<length {
                let relative = key - query
                var bucket = relative > 0 ? half : 0
                let distance = abs(relative)
                if distance < maxExact {
                    bucket += distance
                } else {
                    let large = maxExact + Int(Float(log(Float(distance) / Float(maxExact))) * scale)
                    bucket += min(large, half - 1)
                }
                table[query * length + key] = Int32(bucket)
            }
        }
        return MLXArray(table, [length, length])
    }
}
