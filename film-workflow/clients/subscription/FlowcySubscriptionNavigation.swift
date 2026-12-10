import AppKit
import Foundation

@MainActor
final class FlowcySubscriptionNavigation {
    static let shared = FlowcySubscriptionNavigation()
    private var lastOpened: Date?

    // Concurrent speech chunks or reference uploads can receive the same refusal.
    func showPlans(now: Date = Date(), open: (URL) -> Bool = NSWorkspace.shared.open) {
        if let lastOpened, now.timeIntervalSince(lastOpened) < 5 { return }
        if open(BackendConfig.flowcyBillingURL) { lastOpened = now }
    }
}
