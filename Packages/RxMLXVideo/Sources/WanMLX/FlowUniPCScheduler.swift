import Foundation
import MLX

/// UniPC multistep solver for flow matching (order 2, bh2, predict-x0,
/// lower order on the final step), ported from `wan/sampler.py`.
///
/// Every coefficient is a scalar, so they are computed in `Double` on the CPU;
/// the reference does the same work in float64 on its CPU stream. Only the
/// tensor updates run on the GPU, in float32, and the result is cast back to
/// the latent dtype as the reference does.
struct FlowUniPCScheduler {
    let trainTimesteps = 1000
    let solverOrder = 2
    private(set) var sigmas: [Double] = []
    private(set) var timesteps: [Int32] = []

    private var modelOutputs: [MLXArray?] = [nil, nil]
    private var lowerOrderNumbers = 0
    private var lastSample: MLXArray?
    private var thisOrder = 1
    private(set) var stepIndex = 0
    /// The latest x₀ prediction, for previews.
    private(set) var predictedSample: MLXArray?

    init(steps: Int, shift: Double) {
        // Base schedule with shift 1: sigma_max = 0.999, sigma_min = 0.
        let base: [Double] = (0..<trainTimesteps).map { i in
            let t = Double(i) / Double(trainTimesteps - 1)
            let lin = 1 + (1 / Double(trainTimesteps) - 1) * t // linspace(1, 1/1000, 1000)
            return lin
        }
        let ascending = Array(base.reversed())
        let sigmaMax = Double(Float(1 - ascending[0]))
        let sigmaMin = Double(Float(1 - ascending[trainTimesteps - 1]))

        var s: [Double] = (0...steps).map { i in
            sigmaMax + (sigmaMin - sigmaMax) * Double(i) / Double(steps)
        }
        s.removeLast()
        s = s.map { Double(Float(shift * $0 / (1 + (shift - 1) * $0))) }
        timesteps = s.map { Int32(Float($0 * Double(trainTimesteps))) }
        sigmas = s + [0]
    }

    private func lambda(_ sigma: Double) -> Double {
        // log(alpha / sigma) with alpha = 1 - sigma; +inf at sigma = 0.
        log(1 - sigma) - log(sigma)
    }

    /// Advances one step. `modelOutput` is the guided flow prediction.
    mutating func step(_ modelOutput: MLXArray, sample input: MLXArray) -> MLXArray {
        let dtype = input.dtype
        let sigma = sigmas[stepIndex]
        let converted = input.asType(.float32) - Float(sigma) * modelOutput.asType(.float32)
        predictedSample = converted

        var sample = input
        if stepIndex > 0, let lastSample {
            sample = corrector(converted, last: lastSample, current: input, order: thisOrder).asType(dtype)
        }

        modelOutputs[0] = modelOutputs[1]
        modelOutputs[1] = converted

        let remaining = timesteps.count - stepIndex
        thisOrder = min(min(solverOrder, remaining), lowerOrderNumbers + 1)
        lastSample = sample
        let next = predictor(sample: sample, order: thisOrder).asType(dtype)
        if lowerOrderNumbers < solverOrder { lowerOrderNumbers += 1 }
        stepIndex += 1
        return next
    }

    private func coefficients(h: Double, order: Int) -> (hPhi1: Double, bH: Double, b: [Double]) {
        let hh = -h
        let hPhi1 = expm1(hh)
        var hPhiK = hPhi1 / hh - 1
        var factorial = 1.0
        let bH = expm1(hh)
        var b: [Double] = []
        for i in 1...order {
            b.append(hPhiK * factorial / bH)
            factorial *= Double(i + 1)
            hPhiK = hPhiK / hh - 1 / factorial
        }
        return (hPhi1, bH, b)
    }

    private func predictor(sample x: MLXArray, order: Int) -> MLXArray {
        let m0 = modelOutputs[1]!
        let sigmaT = sigmas[stepIndex + 1], sigmaS0 = sigmas[stepIndex]
        let alphaT = 1 - sigmaT
        let h = lambda(sigmaT) - lambda(sigmaS0)
        let c = coefficients(h: h, order: order)
        let x32 = x.asType(.float32)

        var xt = Float(sigmaT / sigmaS0) * x32 - Float(alphaT * c.hPhi1) * m0
        if order == 2, let m1 = modelOutputs[0] {
            let rk = (lambda(sigmas[stepIndex - 1]) - lambda(sigmaS0)) / h
            let d1 = (m1 - m0) / Float(rk)
            // Order 2 uses rho = 0.5 directly.
            xt = xt - Float(alphaT * c.bH * 0.5) * d1
        }
        return xt
    }

    private func corrector(_ modelT: MLXArray, last: MLXArray, current: MLXArray, order: Int) -> MLXArray {
        let m0 = modelOutputs[1]!
        let sigmaT = sigmas[stepIndex], sigmaS0 = sigmas[stepIndex - 1]
        let alphaT = 1 - sigmaT
        let h = lambda(sigmaT) - lambda(sigmaS0)
        let c = coefficients(h: h, order: order)
        let x32 = last.asType(.float32)

        var rhos: [Double]
        var d1: MLXArray?
        if order == 1 {
            rhos = [0.5]
        } else {
            let rk = (lambda(sigmas[stepIndex - 2]) - lambda(sigmaS0)) / h
            // Solve [[1, 1], [rk, 1]] · rho = b  (R rows are rks^0, rks^1).
            let b0 = c.b[0], b1 = c.b[1]
            let det = 1 * 1 - 1 * rk
            rhos = [(b0 * 1 - 1 * b1) / det, (1 * b1 - rk * b0) / det]
            if let m1 = modelOutputs[0] { d1 = (m1 - m0) / Float(rk) }
        }
        var xt = Float(sigmaT / sigmaS0) * x32 - Float(alphaT * c.hPhi1) * m0
        var correction = Float(rhos.last!) * (modelT - m0)
        if let d1 { correction = correction + Float(rhos[0]) * d1 }
        xt = xt - Float(alphaT * c.bH) * correction
        return xt
    }
}
