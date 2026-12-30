import RxAgentSDK
import Foundation
import SwiftData

/// One agent conversation.
///
/// Threads are free-form rather than owned by a project: each picks its own
/// target, several can run at once, and a thread with no target at all is
/// useful (asking about projects before deciding which to open). That is why
/// this is a top-level `@Model` with a plain `targetUUID` instead of a
/// relationship to any one project type — the five project models have no
/// common supertype, and a relationship to each would make retargeting a
/// schema-level operation.
@Model
final class AgentThread {
    var id: UUID = UUID()
    var title: String = ""
    /// The first line of the first thing the user said, captured when that
    /// message is recorded. Lets `displayTitle` answer without faulting in and
    /// sorting every message — the thread menu asks for every thread's title
    /// on each window update, which made typing and streaming hang.
    var autoTitle: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    /// Kept at the top of the thread menu. Survives archiving order changes.
    var isPinned: Bool = false

    // MARK: - Target

    var targetKind: String = AgentTargetKind.none.rawValue
    var targetUUID: UUID?

    /// The film the thread works on. Threads live in the app-level store, so
    /// this is the only link back to the package that holds the target.
    var documentID: UUID?
    var documentPath: String?

    /// Retain the old thread column so existing transcripts open without
    /// migrating the app store. No saved thread starts an automated run.
    var modeRaw: String = ""

    // MARK: - Backend

    /// Empty means "follow `AgentSettings.shared.defaultBackend`". Stored rather
    /// than resolved so a thread started on Codex keeps answering on Codex after
    /// the user changes the app default.
    var backendRaw: String = ""

    /// Identity of the ACP client for this conversation.
    var acpClientJSON: String?

    /// Retained until the first preparation can resolve the installation on this Mac.
    var inheritedACPClientID: String?

    /// Native session ids for CLI backends, keyed by `AgentBackend.rawValue`,
    /// as JSON.
    ///
    /// Per-backend rather than a single field because Claude Code and Codex
    /// session ids are not interchangeable: handing one to the other resumes
    /// nothing and, worse, can make the CLI create a junk session. Same reason
    /// rxcode's `ChatThread` keeps `providerSessionIdsJSON`.
    var providerSessionIDsJSON: String?
    /// Non-secret SDK account scopes. A CLI session can only resume in the
    /// account directory that created it.
    var providerSessionScopes: [String: String]?
    var fastModeOverrides: [String: Bool]?

    /// Per-backend model overrides keyed by `AgentBackend.rawValue`, as JSON.
    /// Empty or missing means "follow the model set in Settings › AI Provider".
    ///
    /// Keyed per backend for the same reason the session ids above are: the
    /// namespaces don't meet. `sonnet` means nothing to Codex, and `gpt-5.5`
    /// means nothing to Claude Code, so a thread that switches engines has to
    /// remember a model for each rather than carry one across.
    var modelOverridesJSON: String?

    /// Per-backend thinking-level overrides keyed by `AgentBackend.rawValue`, as
    /// JSON. Empty or missing means "follow Settings, then the engine default".
    ///
    /// Keyed per backend and separate from `modelOverridesJSON` because the
    /// levels are neither shared nor uniform: Codex publishes them per model
    /// (`low`/`medium`/`high`/`xhigh`, sometimes `ultra`), Claude Code accepts
    /// its own set, and a level one engine never heard of fails every turn.
    var effortOverridesJSON: String?

    // MARK: - Content

    @Relationship(deleteRule: .cascade, inverse: \AgentMessage.thread)
    var messages: [AgentMessage] = []

    /// The SDK's message/block order. Tool blocks reference the separate tool
    /// rows so arriving results update in place without duplicating cards.
    /// Nil on histories saved before ordered transcript snapshots were added.
    var transcriptJSON: String?

    /// Rolling summary of turns that have been compacted away.
    ///
    /// Older turns are folded into this rather than replayed verbatim; on Apple
    /// Intelligence the window is small enough that a long conversation cannot
    /// be replayed at all.
    var summary: String = ""

    init(
        title: String = "",
        target: AgentTarget = .none,
        backend: AgentBackend? = nil
    ) {
        self.id = UUID()
        self.title = title
        self.createdAt = Date()
        self.updatedAt = Date()
        self.isPinned = false
        self.targetKind = target.kind.rawValue
        self.targetUUID = target.projectUUID
        self.backendRaw = backend?.rawValue ?? ""
        self.providerSessionIDsJSON = nil
        self.modelOverridesJSON = nil
        self.effortOverridesJSON = nil
        self.messages = []
        self.summary = ""
    }

    // MARK: - Accessors

    var target: AgentTarget {
        get {
            AgentTarget(
                kind: AgentTargetKind(rawValue: targetKind) ?? .none,
                projectUUID: targetUUID
            )
        }
        set {
            targetKind = newValue.kind.rawValue
            targetUUID = newValue.projectUUID
        }
    }

    /// The thread's backend override, or nil to follow the app default.
    var backendOverride: AgentBackend? {
        get { backendRaw.isEmpty ? nil : AgentBackend(rawValue: backendRaw) }
        set { backendRaw = newValue?.rawValue ?? "" }
    }

    var orderedMessages: [AgentMessage] {
        messages.sorted { $0.createdAt < $1.createdAt }
    }

    /// Text turns that still count toward what we send the model.
    var liveTextMessages: [AgentMessage] {
        orderedMessages.filter { !$0.isCompacted && $0.kindEnum == .text }
    }

    /// The title shown in the thread menu. Falls back to the first thing the
    /// user said, so a thread is recognizable without being named by hand.
    var displayTitle: String {
        if !title.isEmpty { return title }
        if !autoTitle.isEmpty { return autoTitle }
        return "New Thread"
    }

    /// Fills `autoTitle` from the earliest user text message, once.
    ///
    /// A linear scan rather than `orderedMessages`: only the earliest match is
    /// needed, not the whole transcript sorted.
    func refreshAutoTitleIfNeeded() {
        guard autoTitle.isEmpty else { return }
        let first = messages
            .filter { $0.roleEnum == .user && $0.kindEnum == .text && !$0.content.isEmpty }
            .min { $0.createdAt < $1.createdAt }
        guard let first else { return }
        autoTitle = Self.titleLine(from: first.content)
    }

    static func titleLine(from content: String) -> String {
        // Keep the full directions in replayable history, but use the same
        // readable preset labels as the chat bubble before truncating.
        let line = AgentPreset.displayText(content)
            .split(separator: "\n")
            .first
            .map(String.init) ?? content
        return line.count > 48 ? String(line.prefix(48)) + "…" : line
    }

    // MARK: - Provider sessions

    func providerSessionID(for backend: AgentBackend) -> String? {
        Self.decodeMap(providerSessionIDsJSON)[backend.rawValue]
    }

    func setProviderSessionID(_ id: String?, for backend: AgentBackend) {
        providerSessionIDsJSON = Self.setting(id, for: backend, in: providerSessionIDsJSON)
    }

    /// Drops every stored resume id. Called when the transcript is cleared or
    /// compacted hard enough that the CLI's own history would disagree with ours.
    func clearProviderSessionIDs() {
        providerSessionIDsJSON = nil
        providerSessionScopes = nil
    }

    // MARK: - Model overrides

    /// The model this thread pins for `backend`, or nil to follow Settings.
    func modelOverride(for backend: AgentBackend) -> String? {
        Self.decodeMap(modelOverridesJSON)[backend.rawValue]
    }

    func setModelOverride(_ id: String?, for backend: AgentBackend) {
        modelOverridesJSON = Self.setting(id, for: backend, in: modelOverridesJSON)
    }

    // MARK: - Thinking level overrides

    /// The thinking level this thread pins for `backend`, or nil to follow
    /// Settings and then the engine's own default.
    func effortOverride(for backend: AgentBackend) -> String? {
        Self.decodeMap(effortOverridesJSON)[backend.rawValue]
    }

    func setEffortOverride(_ level: String?, for backend: AgentBackend) {
        effortOverridesJSON = Self.setting(level, for: backend, in: effortOverridesJSON)
    }

    // MARK: - Per-backend JSON maps

    private static func decodeMap(_ json: String?) -> [String: String] {
        guard let json,
              let data = json.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return map
    }

    /// Returns `json` with `backend`'s entry set to `value`, or removed when it
    /// is nil or empty.
    private static func setting(
        _ value: String?,
        for backend: AgentBackend,
        in json: String?
    ) -> String? {
        var map = decodeMap(json)
        if let value, !value.isEmpty {
            map[backend.rawValue] = value
        } else {
            map.removeValue(forKey: backend.rawValue)
        }
        return (try? JSONEncoder().encode(map))
            .flatMap { String(data: $0, encoding: .utf8) }
    }
}

extension AgentThread {
    /// A thread the user is about to start chatting in.
    ///
    /// Inherits the engine, model and thinking level the user last picked in any
    /// thread's engine menu (see `AgentSettings.rememberPick`), so a new thread keeps
    /// answering on what they were using rather than resetting to the app
    /// default. Threads that already exist keep their own picks.
    @MainActor
    static func startingFromLastPick(target: AgentTarget) -> AgentThread {
        let thread = AgentThread(target: target)
        let settings = AgentSettings.shared
        thread.backendRaw = settings.lastPickedBackendRaw
        thread.modelOverridesJSON = settings.lastPickedModelOverridesJSON
        thread.effortOverridesJSON = settings.lastPickedEffortOverridesJSON
        #if os(macOS)
        thread.inheritedACPClientID = settings.lastPickedACPClientID
        #endif
        return thread
    }
}

#if os(macOS)
// ACP selection is per conversation, just like native engine/model overrides.
extension AgentThread {
    var configuredACPClient: ManagedACPClient? {
        acpClientJSON?.data(using: .utf8).flatMap { try? JSONDecoder().decode(ManagedACPClient.self, from: $0) }
    }

    /// Resolve the latest installation without reviving a removed or disabled profile.
    /// New conversations resolve the current installation of the previously selected client.
    @MainActor
    func availableACPClient(in store: AgentManagementStore) -> ManagedACPClient? {
        guard store.manager.lastStorageError == nil else { return nil }
        if acpClientJSON != nil {
            guard let pinned = configuredACPClient else { return nil }
            return store.clients.first { $0.id == pinned.id && $0.enabled }
        }
        return store.clients.first { $0.id == inheritedACPClientID && $0.enabled } ?? store.selected
    }

    @MainActor
    func pinACPClientIfNeeded(in store: AgentManagementStore) throws {
        guard acpClientJSON == nil, let client = availableACPClient(in: store) else { return }
        if inheritedACPClientID != client.id, modelOverride(for: .acp) != nil {
            setModelOverride(nil, for: .acp)
        }
        acpClientJSON = String(decoding: try JSONEncoder().encode(client), as: UTF8.self)
        inheritedACPClientID = nil
    }

    func selectACPClient(_ client: ManagedACPClient) throws {
        guard client.enabled else { return }
        if configuredACPClient != client {
            let configuration = String(data: try JSONEncoder().encode(client), encoding: .utf8)
            if configuredACPClient?.id != client.id {
                setModelOverride(nil, for: .acp)
                setEffortOverride(nil, for: .acp)
                setProviderSessionID(nil, for: .acp)
            }
            acpClientJSON = configuration
        }
        inheritedACPClientID = nil
        backendOverride = .acp
    }
}
#endif
