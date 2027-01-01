import Foundation
import Observation

/// Apple's on-device model is the only one that hears a show on iPhone and iPad.
/// The shared director checks permissions again after inference and before a cut.
@MainActor @Observable
final class DirectorAgent {
    @ObservationIgnored var settingsChanged: (() -> Void)?
    @ObservationIgnored private let triage: DirectorTriage
    var isEnabled = false {
        didSet { settingsChanged?() }
    }
    private(set) var working = false
    private(set) var errors: [UUID: String] = [:]

    init(triage: DirectorTriage.Decide? = nil) { self.triage = DirectorTriage(decide: triage) }

    static var unavailable: String? { DirectorTriage.unavailable }

    func prepare() { if isEnabled { triage.prewarm() } }

    func forget(except events: Set<UUID>) { errors = errors.filter { events.contains($0.key) } }

    func interpret(_ request: DirectorRequest, for event: UUID) async throws -> DirectorCue? {
        guard isEnabled else { return nil }
        if let reason = triage.unavailable {
            errors[event] = reason
            return nil
        }
        working = true
        defer { working = false }
        do {
            let cue = try await triage(request, canDraw: false)
            return isEnabled ? cue : nil
        } catch {
            if !Task.isCancelled { errors[event] = error.localizedDescription }
            throw error
        }
    }
}
