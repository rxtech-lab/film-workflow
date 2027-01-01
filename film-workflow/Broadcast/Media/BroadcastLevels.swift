import Foundation
import Observation

/// The loudest sample of each input and of the program mix since the last report, from 0 to 1.
nonisolated struct BroadcastPeaks: Equatable, Sendable {
    /// Before the fader, so a muted or lowered input still shows that it has a signal.
    var inputs: [BroadcastInputKey: Float] = [:]
    var left: Float = 0
    var right: Float = 0

    mutating func merge(_ other: Self) {
        inputs.merge(other.inputs, uniquingKeysWith: max)
        left = max(left, other.left)
        right = max(right, other.right)
    }
}

/// Decibels, and a fader that gives the audible range most of its travel.
nonisolated enum BroadcastGain {
    static let floor = -60.0
    static let maximum = 2.0
    /// Where the fader leaves the level unchanged.
    static let unity = position(1)

    static func decibels(_ amplitude: Double) -> Double {
        amplitude > 0 ? max(floor, 20 * log10(amplitude)) : floor
    }

    static func position(_ volume: Double) -> Double { cbrt(min(maximum, max(0, volume)) / maximum) }

    static func volume(_ position: Double) -> Double {
        let position = min(1, max(0, position))
        // Unity is easy to find again without looking.
        return abs(position - unity) < 0.012 ? 1 : maximum * position * position * position
    }

    static func label(_ volume: Double) -> String {
        guard volume > 0.001 else { return "−∞ dB" }
        let value = (20 * log10(volume) * 10).rounded() / 10
        return (value == 0 ? 0 : value).formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false))) + " dB"
    }
}

/// Rises at once, falls slowly enough to read, and holds the last peak.
nonisolated struct BroadcastMeter: Equatable, Sendable {
    private(set) var level = BroadcastGain.floor
    private(set) var peak = BroadcastGain.floor
    private var held = 0.0
    private static let fall = 26.0
    private static let hold = 1.4

    mutating func advance(to amplitude: Double, after seconds: Double) {
        let now = BroadcastGain.decibels(amplitude)
        level = max(now, level - Self.fall * seconds)
        if now >= peak {
            peak = now
            held = 0
        } else {
            held = min(Self.hold, held + seconds)
            if held >= Self.hold { peak = max(level, peak - Self.fall * seconds) }
        }
        if peak <= BroadcastGain.floor { held = 0 }
    }
}

/// Changes with every frame while there is sound. Only the meters may read it.
@MainActor @Observable
final class BroadcastLevels {
    private(set) var inputs: [BroadcastInputKey: BroadcastMeter] = [:]
    private(set) var left = BroadcastMeter()
    private(set) var right = BroadcastMeter()
    @ObservationIgnored private var last: Double?

    func update(_ peaks: BroadcastPeaks, at time: Double) {
        let seconds = min(0.5, max(0, time - (last ?? time)))
        last = time
        func next(_ meter: BroadcastMeter, _ amplitude: Float) -> BroadcastMeter {
            var meter = meter
            meter.advance(to: Double(amplitude), after: seconds)
            return meter
        }
        // Silence settles, so an idle desk stops redrawing.
        let inputs = peaks.inputs.reduce(into: [:]) { $0[$1.key] = next(self.inputs[$1.key] ?? .init(), $1.value) }
        let left = next(left, peaks.left), right = next(right, peaks.right)
        if inputs != self.inputs { self.inputs = inputs }
        if left != self.left { self.left = left }
        if right != self.right { self.right = right }
    }

    func reset() {
        inputs = [:]
        left = .init()
        right = .init()
        last = nil
    }
}
