import AppKit
import AuthenticationServices

/// Connects a channel in the system's sign-in sheet.
///
/// The backend holds the client secret and the tokens. What comes back here is
/// a one-time ticket that is only good together with this account's session.
@MainActor
final class SocialSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    enum Failure: LocalizedError {
        case expired, failed
        var errorDescription: String? {
            switch self {
            case .expired: return String(localized: "This sign-in took too long. Try again.")
            case .failed: return String(localized: "The channel could not be connected. Try again.")
            }
        }
    }

    /// The connected channel, or nil when the person cancelled.
    func connect(_ platform: String, api: SocialAPI = .shared) async throws -> SocialAccount? {
        let start = try await api.startSignIn(platform)
        guard let url = URL(string: start.url), url.scheme == "https" else { throw Failure.failed }
        guard let callback = try await authenticate(url, scheme: start.callbackScheme) else { return nil }
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        switch value("error") {
        case "cancelled": return nil
        case "expired": throw Failure.expired
        case .some: throw Failure.failed
        case nil: break
        }
        guard value("state") == start.state, let ticket = value("ticket") else { throw Failure.failed }
        return try await api.finishSignIn(platform, state: start.state, ticket: ticket)
    }

    private func authenticate(_ url: URL, scheme: String) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { callback, error in
                if let callback { continuation.resume(returning: callback) }
                else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { continuation.resume(returning: nil) }
                else { continuation.resume(throwing: error ?? Failure.failed) }
            }
            session.presentationContextProvider = self
            self.session = session
            if !session.start() { continuation.resume(throwing: Failure.failed) }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? ASPresentationAnchor()
    }
}
