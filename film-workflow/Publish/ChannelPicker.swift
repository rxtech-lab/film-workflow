import SwiftUI

/// Which connected channel to publish to, and signing in to new ones.
struct ChannelPicker: View {
    @MainActor
    @Observable
    final class Model {
        private(set) var platforms: [SocialPlatform]?
        private(set) var isConnecting = false
        private(set) var status: String?
        var selectedID: String?
        var error: String?
        private(set) var needsSignIn = false
        @ObservationIgnored private let api: SocialAPI
        @ObservationIgnored private let signIn = SocialSignIn()

        init(api: SocialAPI = .shared) { self.api = api }

        var accounts: [SocialAccount] { platforms?.flatMap(\.accounts) ?? [] }
        var usable: [SocialAccount] { accounts.filter { !$0.needsReconnect } }
        var selected: SocialAccount? { usable.first { $0.id == selectedID } }

        func load() async {
            error = nil
            do {
                platforms = try await api.platforms()
                needsSignIn = false
                if selected == nil { selectedID = usable.first?.id }
            } catch is CancellationError {
            } catch {
                if case .notSignedIn? = error as? BackendError { needsSignIn = true }
                if case .unauthorized? = error as? BackendError { needsSignIn = true }
                self.error = error.localizedDescription
            }
        }

        func connect(_ platform: SocialPlatform) {
            guard !isConnecting else { return }
            isConnecting = true
            status = String(localized: "Finish signing in to \(platform.name) in the browser…")
            Task {
                defer { isConnecting = false; status = nil }
                do {
                    guard let account = try await signIn.connect(platform.id, api: api) else { return }
                    platforms = try await api.platforms()
                    selectedID = account.id
                } catch { self.error = error.localizedDescription }
            }
        }

        func disconnect(_ account: SocialAccount) {
            isConnecting = true
            status = String(localized: "Disconnecting \(account.title)…")
            Task {
                defer { isConnecting = false; status = nil }
                do {
                    try await api.disconnect(account)
                    if selectedID == account.id { selectedID = nil }
                    platforms = try await api.platforms()
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    @Bindable var model: Model
    @State private var disconnecting: SocialAccount?

    var body: some View {
        Group {
            if let platforms = model.platforms {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        ForEach(platforms) { section(for: $0) }
                    }
                    .padding(20)
                }
            } else if model.needsSignIn {
                SignInNeeded(retry: { await model.load() })
            } else if let error = model.error {
                PublishLoadError(message: error) { Task { await model.load() } }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .statusOverlay(model.status)
        .task { if model.platforms == nil { await model.load() } }
        .alert("Couldn’t update your channels", isPresented: Binding(get: { model.error != nil && model.platforms != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.error ?? "") }
        .confirmationDialog("Disconnect \(disconnecting?.title ?? "")?", isPresented: Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }),
                            titleVisibility: .visible, presenting: disconnecting) { account in
            Button("Disconnect", role: .destructive) { model.disconnect(account) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Published videos stay online and their past numbers are kept, but new numbers stop until you connect again.")
        }
    }

    @ViewBuilder
    private func section(for platform: SocialPlatform) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(platform.name, systemImage: SocialPlatform.symbol(for: platform.id)).font(.headline)
                Spacer()
                if !platform.accounts.isEmpty {
                    Button("Add Channel…") { model.connect(platform) }.disabled(!platform.available || model.isConnecting)
                }
            }
            if platform.accounts.isEmpty {
                VStack(spacing: 12) {
                    Text(platform.available
                         ? "Connect your channel to publish straight from FlowcyCut and see how each video does."
                         : "Publishing to \(platform.name) isn’t available on this server yet.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if platform.available {
                        Button("Connect \(platform.name)…") { model.connect(platform) }
                            .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.isConnecting)
                            .accessibilityIdentifier("publish.connect.\(platform.id)")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 44)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], spacing: 12) {
                    ForEach(platform.accounts) { card(for: $0, on: platform) }
                }
            }
        }
    }

    private func card(for account: SocialAccount, on platform: SocialPlatform) -> some View {
        let isSelected = model.selected?.id == account.id
        return Button {
            if account.needsReconnect { model.connect(platform) } else { model.selectedID = account.id }
        } label: {
            HStack(spacing: 12) {
                AsyncImage(url: account.avatarUrl.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() } placeholder: {
                    Image(systemName: "person.crop.circle").resizable().foregroundStyle(.tertiary)
                }
                .frame(width: 40, height: 40).clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.title).fontWeight(.medium).lineLimit(1)
                    if account.needsReconnect {
                        Label("Sign in again", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    } else if let handle = account.handle {
                        Text(handle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if isSelected { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint) }
            }
            .padding(12)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu { Button("Disconnect…", role: .destructive) { disconnecting = account } }
    }
}

// MARK: - Shared pieces

/// Shown where an account is needed and nobody is signed in.
struct SignInNeeded: View {
    let retry: () async -> Void
    @State private var signingIn = false

    var body: some View {
        VStack(spacing: 12) {
            StudioEmptyState(title: "Sign in to publish", symbol: "person.crop.circle",
                             message: "Your RxLab account keeps your channels connected and collects their numbers.")
                .frame(maxHeight: 150)
            Button("Sign In…") { signingIn = true }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $signingIn, onDismiss: { Task { await retry() } }) { SignInSheet(auth: .shared) }
    }
}

struct PublishLoadError: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Couldn’t Load", systemImage: "wifi.exclamationmark")
        } description: { Text(message) } actions: { Button("Try Again", action: retry) }
    }
}

extension View {
    /// What is happening right now, floating over the content it is about.
    func statusOverlay(_ status: String?, cancel: (() -> Void)? = nil) -> some View {
        overlay(alignment: .bottom) {
            if let status {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(status).font(.callout)
                    if let cancel { Button("Cancel", action: cancel).controlSize(.small) }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.separator) }
                .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityElement(children: .combine)
            }
        }
        .animation(.easeOut(duration: 0.2), value: status)
    }
}
