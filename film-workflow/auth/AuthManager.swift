import Foundation
import Observation
import OSLog
import RxAuthSwift

@Observable
@MainActor
final class AuthManager {
    static let shared = AuthManager()

    private let tokenStorage: any TokenStorageProtocol
    let oauthManager: OAuthManager?
    private let sessionClient: AuthSessionClient?
    private let refreshUsage: () async -> Void
    private let refreshSubscription: () async -> Void
    private let logger = Logger(subsystem: "rxlab.film-workflow", category: "Authentication")

    private(set) var isLoading = false
    private(set) var error: String?
    private(set) var restoreError: String?
    private var restorationPending: Bool
    private var restoredUser: User?

    private static func tokenStorage(for service: String) -> any TokenStorageProtocol {
        // A sheet or subscription refresh can reach the shared manager even
        // when the test host skips the normal startup restoration.
        #if DEBUG
        if NSClassFromString("XCTestCase") != nil { return InMemoryTokenStorage() }
        #endif
        return AccountTokenStorage(serviceName: service)
    }

    private convenience init() {
        let service = AppConfig.keychainService + ".auth"
        self.init(
            configuration: BackendConfig.hasOAuthConfiguration ? RxAuthConfiguration(
                issuer: BackendConfig.oidcIssuer,
                clientID: BackendConfig.clientID,
                redirectURI: BackendConfig.redirectURI,
                scopes: BackendConfig.scopes,
                // Without these paths every passkey capability flag on
                // OAuthManager stays false and the SDK reports "Passkey sign in
                // is not configured for this app".
                passkeyChallengePath: "/api/oauth/passkey/authenticate/options",
                passkeyVerificationPath: "/api/oauth/passkey/authenticate/verify",
                passkeyRegistrationChallengePath: "/api/oauth/passkey/register/options",
                passkeyRegistrationVerificationPath: "/api/oauth/passkey/register/verify",
                passkeyUpgradeChallengePath: "/api/oauth/passkey/upgrade/options",
                passkeyUpgradeVerificationPath: "/api/oauth/passkey/upgrade/verify",
                passkeyAccountCreationOptionsPath: "/api/oauth/passkey/account-creation/options",
                passkeyAccountCreationVerifyPath: "/api/oauth/passkey/account-creation/verify",
                // Must match the `webcredentials:rxlab.app` entitlement and the
                // AASA served at https://rxlab.app/.well-known/apple-app-site-association.
                // Pinned rather than left nil: the SDK would otherwise fall back
                // to the issuer host (auth.rxlab.app), which the AASA does not
                // cover, and every assertion would fail.
                passkeyRelyingPartyIdentifier: "rxlab.app",
                keychainServiceName: service
            ) : nil,
            tokenStorage: Self.tokenStorage(for: service)
        )
    }

    init(configuration: RxAuthConfiguration?, tokenStorage: any TokenStorageProtocol,
         session: URLSession? = nil,
         refreshUsage: @escaping () async -> Void = { await FlowcyUsageStore.shared.refresh() },
         refreshSubscription: @escaping () async -> Void = { await SubscriptionStore.shared.refresh() }) {
        self.tokenStorage = tokenStorage
        self.refreshUsage = refreshUsage
        self.refreshSubscription = refreshSubscription
        restorationPending = configuration != nil
        oauthManager = configuration.map {
            OAuthManager(configuration: $0, tokenStorage: InteractiveAuthTokenStorage(storage: tokenStorage))
        }
        sessionClient = configuration.map { AuthSessionClient(configuration: $0, storage: tokenStorage, session: session) }
    }

    var authState: AuthenticationState {
        if restoredUser != nil || oauthManager?.authState == .authenticated { return .authenticated }
        return restorationPending ? .unknown : .unauthenticated
    }

    var isAuthenticated: Bool {
        if case .authenticated = authState { return true }
        return false
    }

    var isRestoring: Bool { restorationPending && !isAuthenticated }
    var currentUser: User? { restoredUser ?? oauthManager?.currentUser }
    var accessToken: String? { tokenStorage.getAccessToken() }

    private var restoreRetryTask: Task<Void, Never>?
    private var restoreAttempts = 0
    private var sessionGeneration = 0

    func checkExistingAuth() async {
        guard let sessionClient else {
            error = "RxLab sign-in is not configured (\(BackendConfig.diagnostics))."
            return
        }
        guard !isLoading, !isAuthenticated else { return }
        cancelRestoreRetry()
        isLoading = true
        restorationPending = true
        restoreError = nil
        let generation = sessionGeneration
        let started = ContinuousClock.now
        defer { if generation == sessionGeneration { isLoading = false } }
        do {
            let user = try await sessionClient.restore()
            guard generation == sessionGeneration else { return }
            restoredUser = user
            restorationPending = false
            restoreAttempts = 0
            error = nil
        } catch is CancellationError {
            return
        } catch AuthSessionClient.SessionError.rejected {
            guard generation == sessionGeneration else { return }
            logger.error("Account restoration failed because the saved session was rejected")
            await signOut()
            error = AuthSessionClient.SessionError.rejected.localizedDescription
            return
        } catch {
            guard generation == sessionGeneration else { return }
            // Keep the saved credentials and the restoring UI through outages.
            restoreError = error.localizedDescription
            let failure = error as NSError
            let elapsed = started.duration(to: .now)
            logger.error("Account restoration failed after \(String(describing: elapsed), privacy: .public) (\(failure.domain, privacy: .public) \(failure.code)): \(failure.localizedDescription, privacy: .private). Retrying automatically.")
            scheduleRestoreRetry()
            return
        }
        if isAuthenticated {
            logger.info("Restored existing authentication session in \(String(describing: started.duration(to: .now)), privacy: .public)")
            isLoading = false
            await refreshUsage()
            await refreshSubscription()
        }
    }

    /// Recover quickly when connectivity returns, without delaying for minutes.
    private func scheduleRestoreRetry() {
        restoreRetryTask?.cancel()
        let delay = min(2 * pow(2.0, Double(restoreAttempts)), 15)
        restoreAttempts = min(restoreAttempts + 1, 3)
        restoreRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.isAuthenticated else { return }
            self.restoreRetryTask = nil
            await self.checkExistingAuth()
        }
    }

    private func cancelRestoreRetry() {
        restoreRetryTask?.cancel()
        restoreRetryTask = nil
    }

    func signIn() async {
        guard let oauthManager else {
            error = "RxLab sign-in is not configured."
            return
        }
        cancelRestoreRetry()
        sessionGeneration += 1
        sessionClient?.cancel()
        restorationPending = false
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            try await oauthManager.authenticate()
            await didSignIn()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func didSignIn() async {
        cancelRestoreRetry()
        sessionGeneration += 1
        sessionClient?.cancel()
        restorationPending = false
        restoredUser = nil
        restoreError = nil
        error = nil
        await refreshUsage()
        await refreshSubscription()
    }

    func refreshAccessToken() async throws {
        guard let sessionClient else { throw BackendError.notSignedIn }
        let generation = sessionGeneration
        do {
            guard let user = try await sessionClient.restore(forceRefresh: true) else { throw BackendError.notSignedIn }
            guard generation == sessionGeneration else { throw CancellationError() }
            restoredUser = user
        } catch AuthSessionClient.SessionError.rejected {
            guard generation == sessionGeneration else { throw CancellationError() }
            await signOut()
            throw BackendError.notSignedIn
        }
    }

    func signOut() async {
        cancelRestoreRetry()
        sessionGeneration += 1
        sessionClient?.cancel()
        restorationPending = false
        restoredUser = nil
        restoreError = nil
        error = nil
        restoreAttempts = 0
        isLoading = true
        defer { isLoading = false }
        await oauthManager?.logout()
        FlowcyUsageStore.shared.reset()
        CreditBalanceStore.shared.clear()
        SubscriptionStore.shared.clear()
        // The cached client has the previous user's id baked in; without this
        // the next account's requests would go out under the old id.
        SubscriptionService.shared.invalidate()
        MarketplaceAuthoringService.shared.clearAccess()
    }
}
