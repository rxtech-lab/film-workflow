import Foundation
import MLX

/// Wan 2.1 VAE decoder (latents → RGB frames), ported from `wan/vae.py` and
/// `wan/vae_layers.py`. Channels-last throughout. Text-to-video never
/// encodes, so the encoder half of the checkpoint is ignored.
struct WanVAEDecoder {
    static let cacheFrames = 2
    static let zDim = 16
    static let mean: [Float] = [-0.7571, -0.7089, -0.9113, 0.1075, -0.1745, 0.9653, -0.1517, 1.5508,
                                0.4134, -0.0715, 0.5517, -0.3632, -0.1922, -0.9497, 0.2503, -0.2921]
    static let std: [Float] = [2.8184, 1.4541, 2.3275, 2.6558, 1.2196, 1.7708, 2.6052, 2.0743,
                               3.2687, 2.1526, 2.8652, 1.5579, 1.6382, 1.1253, 2.8251, 1.9160]

    // MARK: Layers

    struct CausalConv3d {
        let weight: MLXArray // [O, kT, kH, kW, I]
        let bias: MLXArray?
        let stride: (Int, Int, Int)
        let temporalPad: Int
        let padH: Int
        let padW: Int

        init(_ bag: WeightBag, _ prefix: String, padding: (Int, Int, Int), stride: (Int, Int, Int) = (1, 1, 1)) throws {
            weight = try bag(prefix + ".weight")
            bias = bag.optional(prefix + ".bias")
            self.stride = stride
            temporalPad = padding.0 * 2
            padH = padding.1
            padW = padding.2
        }

        func callAsFunction(_ input: MLXArray, cache: MLXArray? = nil) -> MLXArray {
            var x = input
            var pad = temporalPad
            if let cache, temporalPad > 0 {
                x = concatenated([cache, x], axis: 1)
                pad = max(0, temporalPad - cache.dim(1))
            }
            if pad > 0 { x = padded(x, widths: [0, [pad, 0], 0, 0, 0]) }
            if padH > 0 || padW > 0 { x = padded(x, widths: [0, 0, [padH, padH], [padW, padW], 0]) }
            let y = stride == (1, 1, 1) ? Self.temporalTaps(x, weight) : conv3d(x, weight, stride: [stride.0, stride.1, stride.2], padding: 0)
            guard let bias else { return y }
            return y + bias
        }

        /// A stride-1 3-D convolution as one 2-D convolution per temporal tap.
        ///
        /// MLX runs `conv3d` as an explicit unfold + GEMM, which materialises
        /// `kT·kH·kW` copies of the input: over 15 GB for the last 832×480
        /// stage. `conv2d` uses an implicit GEMM, so summing `kT` of them gives
        /// the same result in a fraction of the memory.
        static func temporalTaps(_ x: MLXArray, _ weight: MLXArray) -> MLXArray {
            let (b, t, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
            let kT = weight.dim(1)
            let tOut = t - kT + 1
            var y: MLXArray?
            for tap in 0 ..< kT {
                let frames = x[0..., tap ..< tap + tOut].reshaped([b * tOut, h, w, c])
                let out = conv2d(frames, weight[0..., tap])
                y = y.map { $0 + out } ?? out
                // One tap at a time: each conv2d has its own workspace, and
                // letting MLX schedule all of them together multiplies it.
                eval(y!)
            }
            let out = y!
            return out.reshaped([b, tOut, out.dim(1), out.dim(2), out.dim(3)])
        }
    }

    struct ResidualBlock {
        let norm1: MLXArray, conv1: CausalConv3d
        let norm2: MLXArray, conv2: CausalConv3d
        let shortcut: CausalConv3d?

        init(_ bag: WeightBag, _ p: String) throws {
            norm1 = try bag(p + ".norm1.weight")
            conv1 = try CausalConv3d(bag, p + ".conv1", padding: (1, 1, 1))
            norm2 = try bag(p + ".norm2.weight")
            conv2 = try CausalConv3d(bag, p + ".conv2", padding: (1, 1, 1))
            shortcut = bag.optional(p + ".shortcut.weight") == nil ? nil : try CausalConv3d(bag, p + ".shortcut", padding: (0, 0, 0))
        }

        func callAsFunction(_ x: MLXArray, _ cache1: MLXArray?, _ cache2: MLXArray?) -> (MLXArray, MLXArray, MLXArray) {
            let h = shortcut.map { $0(x) } ?? x
            var r = silu(rmsNorm(x, weight: norm1, eps: 1e-12))
            let c1 = WanVAEDecoder.cacheEntry(r, existing: cache1)
            r = conv1(r, cache: cache1)
            r = silu(rmsNorm(r, weight: norm2, eps: 1e-12))
            let c2 = WanVAEDecoder.cacheEntry(r, existing: cache2)
            r = conv2(r, cache: cache2)
            return (h + r, c1, c2)
        }
    }

    struct AttentionBlock {
        let norm: MLXArray
        let qkv: Linear
        let proj: Linear

        init(_ bag: WeightBag, _ p: String) throws {
            norm = try bag(p + ".norm.weight")
            qkv = try Linear(bag, p + ".to_qkv")
            proj = try Linear(bag, p + ".proj")
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            let (b, t, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
            let y = rmsNorm(x.reshaped([b * t, h, w, c]), weight: norm, eps: 1e-12)
            let parts = qkv(y).reshaped([b * t, h * w, 3, c])
            let q = parts[0..., 0..., 0, 0...].reshaped([b * t, 1, h * w, c])
            let k = parts[0..., 0..., 1, 0...].reshaped([b * t, 1, h * w, c])
            let v = parts[0..., 0..., 2, 0...].reshaped([b * t, 1, h * w, c])
            let attn = scaledDotProductAttention(queries: q, keys: k, values: v, scale: 1 / Float(c).squareRoot(), mask: nil)
            let out = proj(attn.squeezed(axis: 1).reshaped([b * t, h, w, c]))
            return out.reshaped([b, t, h, w, c]) + x
        }
    }

    struct Upsample {
        let temporal: Bool
        let conv: MLXArray      // Conv2d [O, 3, 3, I]
        let convBias: MLXArray
        let timeConv: CausalConv3d?

        init(_ bag: WeightBag, _ p: String, temporal: Bool) throws {
            self.temporal = temporal
            conv = try bag(p + ".conv.weight")
            convBias = try bag(p + ".conv.bias")
            timeConv = temporal ? try CausalConv3d(bag, p + ".time_conv", padding: (1, 0, 0)) : nil
        }

        func callAsFunction(_ input: MLXArray, cache: MLXArray?) -> (MLXArray, MLXArray?) {
            var x = input
            let (b, t, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
            var newCache: MLXArray?
            if temporal, let timeConv {
                if let cache {
                    newCache = WanVAEDecoder.cacheEntry(x, existing: cache)
                    x = timeConv(x, cache: cache)
                    // Interleave the two halves of the channels as frames.
                    x = x.reshaped([b, t, h, w, 2, c]).transposed(0, 1, 4, 2, 3, 5).reshaped([b, t * 2, h, w, c])
                } else {
                    // First chunk: no temporal doubling, seed the cache with zeros.
                    newCache = zeros([b, WanVAEDecoder.cacheFrames, h, w, c], dtype: x.dtype)
                }
            }
            let tOut = x.dim(1), cOut = x.dim(4)
            var y = x.reshaped([b * tOut, h, w, cOut])
            // Nearest-neighbour ×2, then a 3×3 conv with 1-pixel zero padding.
            y = broadcast(y.reshaped([b * tOut, h, 1, w, 1, cOut]), to: [b * tOut, h, 2, w, 2, cOut])
                .reshaped([b * tOut, h * 2, w * 2, cOut])
            y = padded(y, widths: [0, 1, 1, 0])
            y = conv2d(y, conv) + convBias
            return (y.reshaped([b, tOut, y.dim(1), y.dim(2), y.dim(3)]), newCache)
        }
    }

    enum StageLayer {
        case residual(ResidualBlock)
        case upsample(Upsample)
    }

    // MARK: Model

    let conv2: CausalConv3d          // post-quant 1×1×1
    let conv1: CausalConv3d          // decoder.conv1
    let middle1: ResidualBlock
    let middleAttention: AttentionBlock
    let middle2: ResidualBlock
    let stages: [[StageLayer]]
    let headNorm: MLXArray
    let headConv: CausalConv3d
    let cacheSlots: Int

    init(weights raw: [String: MLXArray]) throws {
        var arrays: [String: MLXArray] = [:]
        for (key, value) in raw {
            guard key.hasPrefix("decoder.") || key.hasPrefix("conv2.") else { continue }
            var v = value.asType(.float32)
            // PyTorch conv weights → channels-last.
            if key.hasSuffix("weight") {
                if v.ndim == 5 { v = v.transposed(0, 2, 3, 4, 1) } else if v.ndim == 4 { v = v.transposed(0, 2, 3, 1) }
            }
            var name = Self.mapKey(key.replacingOccurrences(of: ".gamma", with: ".weight"))
            // 1×1 convs used as linear layers in attention.
            if (name.contains("to_qkv") || name.contains("proj")) && name.hasSuffix("weight"), v.ndim == 4, v.dim(1) == 1, v.dim(2) == 1 {
                v = v.reshaped([v.dim(0), v.dim(3)])
            }
            if name.contains("norm"), name.hasSuffix("weight"), v.ndim > 1 { v = v.squeezed() }
            if name.hasPrefix("decoder.") { name.removeFirst("decoder.".count) } else { name = "post." + name }
            arrays[name] = v
        }
        let bag = WeightBag(arrays: arrays)

        conv2 = try CausalConv3d(bag, "post.conv2", padding: (0, 0, 0))
        conv1 = try CausalConv3d(bag, "conv1", padding: (1, 1, 1))
        middle1 = try ResidualBlock(bag, "middle_res1")
        middleAttention = try AttentionBlock(bag, "middle_attn")
        middle2 = try ResidualBlock(bag, "middle_res2")
        let temporalUpsample = [true, true, false]
        var stages: [[StageLayer]] = []
        var slots = 1 + 2 + 2
        for i in 0..<4 {
            var stage: [StageLayer] = []
            for j in 0..<3 {
                stage.append(.residual(try ResidualBlock(bag, "upsamples.\(i).\(j)")))
                slots += 2
            }
            if i != 3 {
                stage.append(.upsample(try Upsample(bag, "upsamples.\(i).3", temporal: temporalUpsample[i])))
                if temporalUpsample[i] { slots += 1 }
            }
            stages.append(stage)
        }
        self.stages = stages
        headNorm = try bag("head_norm.weight")
        headConv = try CausalConv3d(bag, "head_conv", padding: (1, 1, 1))
        cacheSlots = slots + 1
    }

    var parameters: [MLXArray] {
        var all = [conv2.weight, conv1.weight, headNorm, headConv.weight]
        for stage in stages {
            for layer in stage {
                switch layer {
                case .residual(let r): all += [r.conv1.weight, r.conv2.weight, r.norm1, r.norm2]
                case .upsample(let u): all += [u.conv, u.convBias]
                }
            }
        }
        return all
    }

    /// `[F', H', W', 16]` latents → `[F'·4 − 3, H'·8, W'·8, 3]` in `[-1, 1]`.
    /// Decodes one latent frame at a time with the causal cache, evaluating
    /// each so intermediate activations are released.
    func decode(_ latents: MLXArray, isCancelled: () -> Bool = { false }, onFrame: ((Int, Int) -> Void)? = nil) throws -> MLXArray {
        let mean = MLXArray(Self.mean).reshaped([1, 1, 1, 1, Self.zDim])
        let std = MLXArray(Self.std).reshaped([1, 1, 1, 1, Self.zDim])
        let scale = 1 / std
        let z = latents.asType(.float32).expandedDimensions(axis: 0) / scale + mean
        let x = conv2(z)
        var cache = [MLXArray?](repeating: nil, count: cacheSlots)
        var outputs: [MLXArray] = []
        let frames = x.dim(1)
        for i in 0..<frames {
            if isCancelled() { throw CancellationError() }
            let (frame, next) = decodeChunk(x[0..., i ..< (i + 1)], cache: cache)
            eval([frame] + next.compactMap { $0 })
            cache = next
            outputs.append(frame)
            onFrame?(i + 1, frames)
        }
        return clip(concatenated(outputs, axis: 1), min: -1.0, max: 1.0)[0]
    }

    /// Decodes just the first latent frame with a fresh cache: one RGB frame,
    /// cheap enough for an occasional preview.
    func decodeFirstFrame(_ latents: MLXArray) -> MLXArray {
        let mean = MLXArray(Self.mean).reshaped([1, 1, 1, 1, Self.zDim])
        let std = MLXArray(Self.std).reshaped([1, 1, 1, 1, Self.zDim])
        let z = latents[0 ..< 1].asType(.float32).expandedDimensions(axis: 0) * std + mean
        let (frame, _) = decodeChunk(conv2(z), cache: [MLXArray?](repeating: nil, count: cacheSlots), keepCache: false)
        return clip(frame, min: -1.0, max: 1.0)[0, 0]
    }

    /// Runs one latent frame through the decoder.
    ///
    /// Up to the last temporal upsample the chunk is processed whole (at most
    /// two frames, at low resolution). From there on every layer is causal in
    /// time and otherwise per-frame, so the high-resolution tail runs one
    /// output frame at a time, carrying the two-frame cache forward. That is
    /// the same computation as running all four frames together, with a
    /// quarter of the live activations.
    ///
    /// With `keepCache` false (previews) the cache is never evaluated, so MLX
    /// never computes it.
    private func decodeChunk(_ input: MLXArray, cache: [MLXArray?], keepCache: Bool = true) -> (MLXArray, [MLXArray?]) {
        var slots = cache
        var index = 0
        func settle(_ x: MLXArray, _ updated: Range<Int>) {
            // Evaluating layer by layer bounds the live temporaries to one
            // block's worth instead of the whole chunk graph.
            eval([x] + (keepCache ? updated.compactMap { slots[$0] } : []))
            Memory.clearCache()
        }

        var x = input
        let conv1Cache = Self.cacheEntry(x, existing: slots[index])
        x = conv1(x, cache: slots[index])
        slots[index] = conv1Cache; index += 1

        var (y, c1, c2) = middle1(x, slots[index], slots[index + 1])
        slots[index] = c1; slots[index + 1] = c2; index += 2
        x = middleAttention(y)
        (y, c1, c2) = middle2(x, slots[index], slots[index + 1])
        slots[index] = c1; slots[index + 1] = c2; index += 2
        x = y
        settle(x, 0 ..< index)

        let tailStage = (stages.lastIndex { stage in
            stage.contains { if case .upsample(let up) = $0 { return up.temporal } else { return false } }
        } ?? -1) + 1

        func run(_ layer: StageLayer, _ x: MLXArray, at index: inout Int) -> MLXArray {
            switch layer {
            case .residual(let block):
                let (out, a, b) = block(x, slots[index], slots[index + 1])
                slots[index] = a; slots[index + 1] = b
                settle(out, index ..< index + 2)
                index += 2
                return out
            case .upsample(let up):
                let (out, c) = up(x, cache: up.temporal ? slots[index] : nil)
                if up.temporal {
                    slots[index] = c
                    settle(out, index ..< index + 1)
                    index += 1
                } else {
                    settle(out, index ..< index)
                }
                return out
            }
        }

        for stage in stages[..<tailStage] {
            for layer in stage { x = run(layer, x, at: &index) }
        }

        let tailStart = index
        var frames: [MLXArray] = []
        for f in 0 ..< x.dim(1) {
            index = tailStart
            var frame = x[0..., f ..< f + 1]
            for stage in stages[tailStage...] {
                for layer in stage { frame = run(layer, frame, at: &index) }
            }
            frame = silu(rmsNorm(frame, weight: headNorm, eps: 1e-12))
            let headCache = Self.cacheEntry(frame, existing: slots[index])
            frame = headConv(frame, cache: slots[index])
            slots[index] = headCache
            settle(frame, index ..< index + 1)
            frames.append(frame)
        }
        return (frames.count == 1 ? frames[0] : concatenated(frames, axis: 1), slots)
    }

    /// Keeps the last two frames (padding with the old cache or zeros) as the
    /// causal context for the next chunk.
    static func cacheEntry(_ x: MLXArray, existing: MLXArray?) -> MLXArray {
        let t = x.dim(1)
        if t >= cacheFrames {
            // A plain slice would be a view that keeps the whole chunk's
            // activation alive until the next chunk; concatenating copies
            // just the two frames.
            return concatenated((t - cacheFrames ..< t).map { x[0..., $0 ..< $0 + 1] }, axis: 1)
        }
        let tail = x
        if let existing {
            return concatenated([existing[0..., (existing.dim(1) - (cacheFrames - t))...], tail], axis: 1)
        }
        var shape = x.shape
        shape[1] = cacheFrames - t
        return concatenated([zeros(shape, dtype: x.dtype), tail], axis: 1)
    }

    /// PyTorch decoder keys → the stage layout above (see `vae.py`).
    static func mapKey(_ key: String) -> String {
        var k = key
        let replacements = [
            ("decoder.middle.0.", "decoder.middle_res1."), ("decoder.middle.1.", "decoder.middle_attn."),
            ("decoder.middle.2.", "decoder.middle_res2."), ("decoder.head.0.", "decoder.head_norm."),
            ("decoder.head.2.", "decoder.head_conv."),
        ]
        for (from, to) in replacements { k = k.replacingOccurrences(of: from, with: to) }
        if k.hasPrefix("decoder.upsamples.") {
            let rest = k.dropFirst("decoder.upsamples.".count)
            if let dot = rest.firstIndex(of: "."), var local = Int(rest[..<dot]) {
                // 4 stages: 3 × (3 res blocks + resample) then 3 res blocks.
                let sizes = [4, 4, 4, 3]
                var stage = 0
                for (s, size) in sizes.enumerated() {
                    if local < size { stage = s; break }
                    local -= size
                }
                k = "decoder.upsamples.\(stage).\(local)" + rest[dot...]
            }
        }
        k = k.replacingOccurrences(of: ".residual.0.", with: ".norm1.")
        k = k.replacingOccurrences(of: ".residual.2.", with: ".conv1.")
        k = k.replacingOccurrences(of: ".residual.3.", with: ".norm2.")
        k = k.replacingOccurrences(of: ".residual.6.", with: ".conv2.")
        k = k.replacingOccurrences(of: ".resample.1.", with: ".conv.")
        return k
    }
}
