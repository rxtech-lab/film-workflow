import Foundation
import RxAuthSwift
import UIKit

/// Shared Flowcy sources read endpoints from this app's Info.plist.
nonisolated enum AppBackendEnvironment {
    static let bundle = Bundle.main
}

nonisolated enum FilmProtocol {
    static let localHostName = ProcessInfo.processInfo.hostName
}

private struct FlowcyAuth: CoreAuthProvider {
    func token() async throws -> String? { try await FilmAccount.shared.token() }
    func refresh() async throws { try await FilmAccount.shared.refresh() }
}

/// The RxLab login that pays for Flowcy models.
@Observable
final class FilmAccount {
    static let shared = FilmAccount()

    let manager: OAuthManager
    private(set) var signedIn: Bool
    private(set) var user: User?
    private(set) var catalog: BackendModelCatalog
    let flowcy: BackendClient
    /// The FlowcyCut server, which hosts audience apps.
    let films = BackendClient(baseURL: BackendConfig.apiBaseURL, auth: FlowcyAuth())
    @ObservationIgnored private let storage: any TokenStorageProtocol
    @ObservationIgnored private let sessions: AuthSessionClient

    private init() {
        let service = "com.rxlab.film-workflow.ios.auth"
        // Sign-in runs in the browser: native passkeys and Apple sign-in need
        // entitlements this app doesn't have yet.
        let configuration = RxAuthConfiguration(
            issuer: BackendConfig.oidcIssuer, clientID: BackendConfig.clientID,
            redirectURI: BackendConfig.redirectURI, scopes: BackendConfig.scopes,
            appleNoncePath: nil, appleNativeSignInPath: nil, keychainServiceName: service
        )
        var storage: any TokenStorageProtocol = AccountTokenStorage(serviceName: service)
        #if DEBUG
        if NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.arguments.contains("-uiTesting") {
            storage = InMemoryTokenStorage()
        }
        #endif
        self.storage = storage
        manager = OAuthManager(configuration: configuration, tokenStorage: InteractiveAuthTokenStorage(storage: storage))
        sessions = AuthSessionClient(configuration: configuration, storage: storage)
        signedIn = storage.getAccessToken() != nil || storage.getRefreshToken() != nil
        let flowcy = BackendClient(baseURL: BackendConfig.flowcyBaseURL, auth: FlowcyAuth(), isFlowcy: true)
        self.flowcy = flowcy
        catalog = .forSession(client: flowcy)
    }

    func didSignIn() {
        user = manager.currentUser
        signedIn = true
    }

    func signOut() async {
        sessions.cancel()
        signedIn = false
        user = nil
        catalog = .forSession(client: flowcy)
        await manager.logout()
        try? storage.clearAll()
    }

    func loadUser() async {
        guard signedIn, user == nil else { return }
        // Offline is not signed out; the name can load next time.
        try? await restore(force: false)
    }

    fileprivate func token() async throws -> String? {
        guard signedIn else { return nil }
        if (storage.getExpiresAt()?.timeIntervalSinceNow ?? 0) <= 30 { try await restore(force: false) }
        return storage.getAccessToken()
    }

    fileprivate func refresh() async throws { try await restore(force: true) }

    private func restore(force: Bool) async throws {
        do {
            let user = try await sessions.restore(forceRefresh: force)
            guard signedIn else { throw BackendError.notSignedIn }
            self.user = user
        } catch AuthSessionClient.SessionError.rejected {
            await signOut()
            throw BackendError.unauthorized
        }
    }
}

nonisolated enum FlowcyChat {
    static func complete(_ body: Data) async throws -> Data {
        do {
            return try await FilmAccount.shared.flowcy.data(
                "api/v1/chat/completions", method: "POST", body: body,
                contentType: "application/json", idempotencyKey: "chat:\(UUID().uuidString)"
            )
        } catch BackendError.modelUnavailable {
            throw FilmError(String(localized: "This model isn’t available on your account. Choose another model."))
        } catch BackendError.flowcySubscriptionRequired {
            throw FilmError(String(localized: "Your account needs a Flowcy plan to use this model."))
        }
    }
}
