import Foundation
import MLX

/// Named tensors a module is built from. Lookup failures name the missing key
/// so a mismatched checkpoint fails loudly at load time.
struct WeightBag {
    var arrays: [String: MLXArray]

    func callAsFunction(_ key: String) throws -> MLXArray {
        guard let value = arrays[key] else { throw WanLoadError.missingTensor(key) }
        return value
    }

    func optional(_ key: String) -> MLXArray? { arrays[key] }

    func expect(_ key: String, shape: [Int]) throws -> MLXArray {
        let value = try self(key)
        guard value.shape == shape else { throw WanLoadError.shapeMismatch(key, expected: shape, actual: value.shape) }
        return value
    }
}

/// `y = x Wᵀ + b`, with PyTorch's `[out, in]` weight layout.
struct Linear {
    let weight: MLXArray
    let bias: MLXArray?

    init(_ bag: WeightBag, _ prefix: String, bias hasBias: Bool = true) throws {
        weight = try bag(prefix + ".weight")
        bias = hasBias ? try bag(prefix + ".bias") : nil
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let y = matmul(x, weight.T)
        guard let bias else { return y }
        return y + bias
    }

    var parameters: [MLXArray] { [weight] + (bias.map { [$0] } ?? []) }
}

/// PyTorch `F.gelu(approximate="tanh")`, as `nn.gelu_approx` in MLX.
func geluTanh(_ x: MLXArray) -> MLXArray {
    0.5 * x * (1 + tanh(sqrt(Float(2) / Float.pi) * (x + 0.044715 * x * x * x)))
}

func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }

/// Emits a resident-memory sample; the worker forwards it to the app.
public typealias MemoryReporter = (_ active: Int, _ peak: Int) -> Void

enum MemorySample {
    static func report(_ reporter: MemoryReporter?) {
        reporter?(Memory.activeMemory, Memory.peakMemory)
    }
}
