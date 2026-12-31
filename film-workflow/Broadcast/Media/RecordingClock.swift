import CoreMedia
import Foundation

/// The same host-clock mapping is used by screen, device, audio and event producers.
nonisolated final class RecordingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var origin = CMClockGetTime(CMClockGetHostTimeClock()).seconds
    private var pauseStart: Double?
    private var pausedDuration: Double = 0
    func reset() { lock.lock(); defer { lock.unlock() }; origin = hostNow; pauseStart = nil; pausedDuration = 0 }
    private var hostNow: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    var elapsed: Double { lock.lock(); defer { lock.unlock() }; return max(0, (pauseStart ?? hostNow) - origin - pausedDuration) }
    var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return pauseStart != nil }
    func pause() { lock.lock(); defer { lock.unlock() }; if pauseStart == nil { pauseStart = hostNow } }
    func resume() { lock.lock(); defer { lock.unlock() }; if let start = pauseStart { pausedDuration += hostNow - start; pauseStart = nil } }
    func time(for sample: CMTime, clock: CMClock? = nil) -> Double? {
        let host = clock.map { CMSyncConvertTime(sample, from: $0, to: CMClockGetHostTimeClock()) } ?? sample
        lock.lock(); defer { lock.unlock() }
        guard pauseStart == nil else { return nil }
        let value = host.seconds - origin - pausedDuration
        return value.isFinite && value >= 0 ? value : nil
    }
}
