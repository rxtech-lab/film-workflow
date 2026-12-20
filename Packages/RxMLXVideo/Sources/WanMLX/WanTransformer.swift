import Foundation
import MLX

/// Wan 2.1 diffusion transformer (text-to-video), ported from `wan/model.py`,
/// `wan/layers.py` and `wan/rope.py`.
///
/// The reference fuses Q/K/V and bakes `1 +` into the modulation scales; this
/// port keeps Q/K/V separate (same result) and adds the 1 at load time the
/// same way, so the arithmetic matches.
struct WanTransformer {
    struct Config {
        var dim: Int
        var ffnDim: Int
        var heads: Int
        var layers: Int
        var freqDim = 256
        var textDim = 4096
        var inDim = 16
        var outDim = 16
        var patch = (t: 1, h: 2, w: 2)
        var eps: Float = 1e-6

        static let t2v13B = Config(dim: 1536, ffnDim: 8960, heads: 12, layers: 30)
    }

    struct Block {
        let q: Linear, k: Linear, v: Linear, o: Linear
        let normQ: MLXArray, normK: MLXArray
        let crossQ: Linear, crossK: Linear, crossV: Linear, crossO: Linear
        let crossNormQ: MLXArray, crossNormK: MLXArray
        let norm3Weight: MLXArray, norm3Bias: MLXArray
        let ffn1: Linear, ffn2: Linear
        /// `[1, 6, dim]` with 1 added at the scale positions (1 and 4).
        let modulation: MLXArray
    }

    let config: Config
    let patchWeight: MLXArray   // [dim, pt, ph, pw, in] (MLX layout)
    let patchBias: MLXArray
    let text1: Linear, text2: Linear
    let time1: Linear, time2: Linear
    let timeProjection: Linear
    let blocks: [Block]
    let headLinear: Linear
    let headModulation: MLXArray // [1, 2, dim] with 1 added at position 1

    init(weights raw: [String: MLXArray], config: Config = .t2v13B) throws {
        self.config = config
        var arrays: [String: MLXArray] = [:]
        for (key, value) in raw {
            var name = key
            if name.contains("weight_scale") { continue }
            if name.hasPrefix("model.") { name.removeFirst(6) }
            arrays[name] = value
        }
        let bag = WeightBag(arrays: arrays)

        // PyTorch Conv3d [O, I, kT, kH, kW] → MLX [O, kT, kH, kW, I].
        let conv = try bag("patch_embedding.weight")
        patchWeight = conv.ndim == 5 ? conv.transposed(0, 2, 3, 4, 1) : conv
        patchBias = try bag("patch_embedding.bias")
        text1 = try Linear(bag, "text_embedding.0")
        text2 = try Linear(bag, "text_embedding.2")
        time1 = try Linear(bag, "time_embedding.0")
        time2 = try Linear(bag, "time_embedding.2")
        timeProjection = try Linear(bag, "time_projection.1")

        let scaleOffsets6 = MLXArray([Float(0), 1, 0, 0, 1, 0]).reshaped([6, 1])
        var blocks: [Block] = []
        for i in 0..<config.layers {
            let p = "blocks.\(i)."
            let modulation = try bag.expect(p + "modulation", shape: [1, 6, config.dim])
            blocks.append(Block(
                q: try Linear(bag, p + "self_attn.q"), k: try Linear(bag, p + "self_attn.k"),
                v: try Linear(bag, p + "self_attn.v"), o: try Linear(bag, p + "self_attn.o"),
                normQ: try bag(p + "self_attn.norm_q.weight"), normK: try bag(p + "self_attn.norm_k.weight"),
                crossQ: try Linear(bag, p + "cross_attn.q"), crossK: try Linear(bag, p + "cross_attn.k"),
                crossV: try Linear(bag, p + "cross_attn.v"), crossO: try Linear(bag, p + "cross_attn.o"),
                crossNormQ: try bag(p + "cross_attn.norm_q.weight"), crossNormK: try bag(p + "cross_attn.norm_k.weight"),
                norm3Weight: try bag(p + "norm3.weight"), norm3Bias: try bag(p + "norm3.bias"),
                ffn1: try Linear(bag, p + "ffn.0"), ffn2: try Linear(bag, p + "ffn.2"),
                modulation: modulation + scaleOffsets6.asType(modulation.dtype)
            ))
        }
        self.blocks = blocks
        headLinear = try Linear(bag, "head.head")
        let head = try bag.expect("head.modulation", shape: [1, 2, config.dim])
        headModulation = head + MLXArray([Float(0), 1]).reshaped([2, 1]).asType(head.dtype)
    }

    var parameters: [MLXArray] {
        var all = [patchWeight, patchBias, headModulation] + text1.parameters + text2.parameters
            + time1.parameters + time2.parameters + timeProjection.parameters + headLinear.parameters
        for b in blocks {
            all += [b.normQ, b.normK, b.crossNormQ, b.crossNormK, b.norm3Weight, b.norm3Bias, b.modulation]
            for l in [b.q, b.k, b.v, b.o, b.crossQ, b.crossK, b.crossV, b.crossO, b.ffn1, b.ffn2] { all += l.parameters }
        }
        return all
    }

    /// Text conditioning projected once per prompt: `[L, 4096]` → `[1, L, dim]`.
    func embedText(_ context: MLXArray) -> MLXArray {
        text2(geluTanh(text1(context.expandedDimensions(axis: 0))))
    }

    /// One denoising evaluation. `x` is `[F, H, W, 16]` (channels-last),
    /// `t` is `[1]`, `context` comes from `embedText`.
    func callAsFunction(_ x: MLXArray, t: MLXArray, context: MLXArray) -> MLXArray {
        let dim = config.dim
        var h = conv3d(x.expandedDimensions(axis: 0), patchWeight,
                       stride: [config.patch.t, config.patch.h, config.patch.w]) + patchBias
        let (fp, hp, wp) = (h.dim(1), h.dim(2), h.dim(3))
        h = h.reshaped([1, fp * hp * wp, dim])

        let tEmb = time2(silu(time1(Self.sinusoidal(dim: config.freqDim, position: t))))
        let e = timeProjection(silu(tEmb)).reshaped([1, 6, dim])

        for block in blocks {
            h = apply(block, h, e: e, grid: (fp, hp, wp), context: context)
        }

        // Head: fused norm + modulate, then project to patch features.
        let he = headModulation + tEmb.expandedDimensions(axis: 1)
        h = layerNorm(h, weight: he[0, 1], bias: he[0, 0], eps: config.eps)
        h = headLinear(h)

        // Unpatchify: (Fp Hp Wp) (pt ph pw c) → (Fp pt) (Hp ph) (Wp pw) c
        let (pt, ph, pw) = config.patch
        let c = config.outDim
        return h[0].reshaped([fp, hp, wp, pt, ph, pw, c])
            .transposed(0, 3, 1, 4, 2, 5, 6)
            .reshaped([fp * pt, hp * ph, wp * pw, c])
    }

    private func apply(_ b: Block, _ x: MLXArray, e: MLXArray, grid: (Int, Int, Int), context: MLXArray) -> MLXArray {
        let m = b.modulation + e
        var x = x
        // Self-attention with fused LayerNorm: weight = scale, bias = shift.
        var y = selfAttention(b, layerNorm(x, weight: m[0, 1], bias: m[0, 0], eps: config.eps), grid: grid)
        x = x + y * m[0..., 2]
        // Cross-attention over the text.
        x = x + crossAttention(b, layerNorm(x, weight: b.norm3Weight, bias: b.norm3Bias, eps: config.eps), context: context)
        // Feed-forward.
        y = b.ffn2(geluTanh(b.ffn1(layerNorm(x, weight: m[0, 4], bias: m[0, 3], eps: config.eps))))
        return x + y * m[0..., 5]
    }

    private func selfAttention(_ b: Block, _ x: MLXArray, grid: (Int, Int, Int)) -> MLXArray {
        let batch = x.dim(0), length = x.dim(1)
        let n = config.heads, d = config.dim / config.heads
        var q = rmsNorm(b.q(x), weight: b.normQ, eps: config.eps).reshaped([batch, length, n, d])
        var k = rmsNorm(b.k(x), weight: b.normK, eps: config.eps).reshaped([batch, length, n, d])
        let v = b.v(x).reshaped([batch, length, n, d])
        q = Self.rope3D(q, grid: grid, headDim: d)
        k = Self.rope3D(k, grid: grid, headDim: d)
        let out = scaledDotProductAttention(
            queries: q.transposed(0, 2, 1, 3), keys: k.transposed(0, 2, 1, 3), values: v.transposed(0, 2, 1, 3),
            scale: 1 / Float(d).squareRoot(), mask: nil)
        return b.o(out.transposed(0, 2, 1, 3).reshaped([batch, length, config.dim]))
    }

    private func crossAttention(_ b: Block, _ x: MLXArray, context: MLXArray) -> MLXArray {
        let batch = x.dim(0), l1 = x.dim(1), l2 = context.dim(1)
        let n = config.heads, d = config.dim / config.heads
        let q = rmsNorm(b.crossQ(x), weight: b.crossNormQ, eps: config.eps).reshaped([batch, l1, n, d]).transposed(0, 2, 1, 3)
        let k = rmsNorm(b.crossK(context), weight: b.crossNormK, eps: config.eps).reshaped([batch, l2, n, d]).transposed(0, 2, 1, 3)
        let v = b.crossV(context).reshaped([batch, l2, n, d]).transposed(0, 2, 1, 3)
        let out = scaledDotProductAttention(queries: q, keys: k, values: v, scale: 1 / Float(d).squareRoot(), mask: nil)
        return b.crossO(out.transposed(0, 2, 1, 3).reshaped([batch, l1, config.dim]))
    }

    // MARK: - Embeddings

    static func sinusoidal(dim: Int, position: MLXArray) -> MLXArray {
        let half = dim / 2
        let p = position.asType(.float32)
        let frequencies = exp(-Float(log(10000.0)) * MLXArray(0 ..< half).asType(.float32) / Float(half))
        let sinusoid = p.expandedDimensions(axis: 1) * frequencies.expandedDimensions(axis: 0)
        return concatenated([cos(sinusoid), sin(sinusoid)], axis: 1).asType(position.dtype)
    }

    /// 3-axis RoPE: frame, height and width sub-bands of each head, each
    /// rotated along its own axis with `traditional` pairing and base 10000.
    static func rope3D(_ x: MLXArray, grid: (Int, Int, Int), headDim: Int, theta: Float = 10000) -> MLXArray {
        let (f, h, w) = grid
        let b = x.dim(0), n = x.dim(2)
        let frameDim = headDim - 4 * (headDim / 6)
        let heightDim = 2 * (headDim / 6)
        let widthDim = 2 * (headDim / 6)

        let xf = x[.ellipsis, 0 ..< frameDim]
        let xh = x[.ellipsis, frameDim ..< (frameDim + heightDim)]
        let xw = x[.ellipsis, (frameDim + heightDim)...]

        // B (f hw) n d -> (B hw) n f d
        var rf = xf.reshaped([b, f, h * w, n, frameDim]).transposed(0, 2, 3, 1, 4).reshaped([b * h * w, n, f, frameDim])
        rf = RoPE(rf, dimensions: frameDim, traditional: true, base: theta, scale: 1, offset: 0)
        rf = rf.reshaped([b, h * w, n, f, frameDim]).transposed(0, 3, 1, 2, 4).reshaped([b, f * h * w, n, frameDim])

        // B (f h w) n d -> (B f w) n h d
        var rh = xh.reshaped([b, f, h, w, n, heightDim]).transposed(0, 1, 3, 4, 2, 5).reshaped([b * f * w, n, h, heightDim])
        rh = RoPE(rh, dimensions: heightDim, traditional: true, base: theta, scale: 1, offset: 0)
        rh = rh.reshaped([b, f, w, n, h, heightDim]).transposed(0, 1, 4, 2, 3, 5).reshaped([b, f * h * w, n, heightDim])

        // B (f h w) n d -> (B f h) n w d
        var rw = xw.reshaped([b, f, h, w, n, widthDim]).transposed(0, 1, 2, 4, 3, 5).reshaped([b * f * h, n, w, widthDim])
        rw = RoPE(rw, dimensions: widthDim, traditional: true, base: theta, scale: 1, offset: 0)
        rw = rw.reshaped([b, f, h, n, w, widthDim]).transposed(0, 1, 2, 4, 3, 5).reshaped([b, f * h * w, n, widthDim])

        return concatenated([rf, rh, rw], axis: -1)
    }
}
