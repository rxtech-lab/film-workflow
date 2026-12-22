import Foundation

/// The interactive app owns refresh and navigation. No helper reads this Keychain.
struct AppBackendAuth: CoreAuthProvider {
    nonisolated init() {}
    func token() async throws -> String? { AuthManager.shared.accessToken }
    func refresh() async throws { try await AuthManager.shared.refreshAccessToken() }
    func requiresSubscription() { FlowcySubscriptionNavigation.shared.showPlans() }
}

nonisolated enum AppBackendEnvironment {
    static let bundle = Bundle.main
}
