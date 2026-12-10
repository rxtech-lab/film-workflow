#if os(macOS)
import RxAgentManagement
#endif
import CoreGraphics
import Foundation
import Observation
import RxAgentSDK
import SwiftData
import os

/// Posted after a tool call that changed the library, so a view showing the
/// item can refresh.
extension Notification.Name {
    static let agentDidMutateProject = Notification.Name("agentDidMutateProject")
}

/// Owns every in-flight agent turn.
///
/// Keyed by **thread**, not by library item, which is the whole reason threads exist:
/// a Remotion turn and a caption turn can be streaming at the same time, and
/// closing the agent window must not cancel either.
///
/// After the RxAgentSDK migration this is a much smaller object. It used to hold
/// the event-to-transcript reducer, the backend dispatch switch, the history
/// replay and the compaction loop; all four now live in `RxAgentSDK.Agent`, one
/// instance per thread. What is left is the three things the SDK cannot know
/// about: **SwiftData persistence**, **caption proposals**, and **which of this
/// app's five engines a thread is pinned to**.
@MainActor
@Observable
final class AgentController {
    static let shared = AgentController()

    @ObservationIgnored private let logger = Logger(subsystem: "rxlab.film-workflow", category: "Agent")

    struct Run {
        var errorMessage: String?
        var preparationFailed = false
        /// Set when the gateway refuses the model this thread is pointed at.
        ///
        /// Separate from `errorMessage` because it is the one failure with a
        /// fix: the message explains, this raises the alert that opens the
        /// picker. The SDK flattens a thrown error into a string before it
        /// reaches `record(_:thread:)`, so the typed rejection is captured in
        /// the transport instead — see `AgentClientFactory.makeClients`.
        var unavailableModel: UnavailableModelNotice?
        /// Set when a turn finishes on a thread the user isn't looking at, so
        /// the thread menu can show a "done" dot.
        var hasUnseenCompletion: Bool = false
    }

    private var runs: [UUID: Run] = [:]

    /// Each thread's unsent composer text.
    ///
    /// Kept apart from `runs` so a keystroke only invalidates the composer.
    /// Inside `Run` it invalidated every view reading any run state — the
    /// thread menu's status icons included — on every character typed.
    private var drafts: [UUID: String] = [:]

    /// One SDK agent per open thread. Created lazily and kept, because a thread
    /// the user switches away from must keep streaming.
    ///
    /// Deliberately *not* `@ObservationIgnored`: the thread view asks for its
    /// agent in `body`, so it has to be told when one appears.
    private var agents: [UUID: Agent] = [:]

    /// MCP holds taken per thread, released when the thread's agent is torn
    /// down. The server is refcounted, so overlapping threads share one.
    @ObservationIgnored private var mcpHolds: Set<UUID> = []
    @ObservationIgnored private var agentACPConfigurations: [UUID: String] = [:]
    @ObservationIgnored private var agentRuntimeRevisions: [UUID: Int] = [:]

    /// Bumped by `cancel(threadID:)`, so a send still awaiting its setup when
    /// the user hits Stop knows not to start the turn it was about to start.
    @ObservationIgnored private var sendGenerations: [UUID: Int] = [:]
    @ObservationIgnored private var transcriptTasks: [UUID: Task<Void, Never>] = [:]

    /// Caption proposals waiting for review, keyed by the captions item they
    /// apply to.
    ///
    /// Keyed by item rather than thread because a proposal can arrive from a
    /// CLI engine, whose tool call comes in over HTTP with no idea which thread
    /// it belongs to. The item id is the only thing both paths know.
    private var proposalsByProject: [UUID: CaptionEditProposal] = [:]

    /// The last config `agent(for:context:container:)` loaded.
    ///
    /// The keychain read is not free and the engine menu needs the same answer
    /// in `body`, so the value is kept rather than re-read. Observed, so a menu
    /// that drew before the first load refreshes once it lands.
    private(set) var lastConfig: AppConfig?

    private init() {}

    // MARK: - Run access

    func run(for threadID: UUID) -> Run {
        runs[threadID] ?? Run()
    }

    func isRunning(_ threadID: UUID) -> Bool {
        agents[threadID]?.phase.isBusy ?? false
    }

    /// Keep an in-flight turn on its process until it completes.
    func runtimeRevision(for threadID: UUID) -> Int {
        if isRunning(threadID), let revision = agentRuntimeRevisions[threadID] { return revision }
        return AgentBackendAvailability.shared.runtimeInstallRevision
    }

    var runningCount: Int {
        agents.reduce(into: 0) { $0 += ($1.value.phase.isBusy ? 1 : 0) }
    }

    func input(for threadID: UUID) -> String {
        drafts[threadID] ?? ""
    }

    func setInput(_ text: String, for threadID: UUID) {
        guard drafts[threadID] ?? "" != text else { return }
        drafts[threadID] = text.isEmpty ? nil : text
    }

    func setError(_ message: String?, for threadID: UUID) {
        mutate(threadID) { $0.errorMessage = message }
    }

    func setUnavailableModel(_ notice: UnavailableModelNotice?, for threadID: UUID) {
        mutate(threadID) { $0.unavailableModel = notice }
    }

    func markSeen(_ threadID: UUID) {
        guard runs[threadID]?.hasUnseenCompletion == true else { return }
        mutate(threadID) { $0.hasUnseenCompletion = false }
    }

    private func mutate(_ threadID: UUID, _ body: (inout Run) -> Void) {
        var run = runs[threadID] ?? Run()
        body(&run)
        runs[threadID] = run
    }

    // MARK: - Agents

    /// The live agent for `thread`, if one has been built.
    ///
    /// Non-throwing and non-async so a view body can ask. `prepare(thread:)`
    /// is what actually builds one.
    func agent(for thread: AgentThread) -> Agent? {
        guard let agent = agents[thread.id] else { return nil }
        #if os(macOS)
        if backend(for: thread) == .acp {
            guard thread.availableACPClient(in: .shared) != nil,
                  agentACPConfigurations[thread.id] == thread.acpClientJSON,
                  agent.activeClientID == AgentClientFactory.clientID(for: .acp) else { return nil }
        }
        #endif
        return agent
    }

    /// Builds the thread's agent if it doesn't have one yet, and applies the
    /// thread's current engine, model and policy to it either way.
    ///
    /// Called from `.task` when a thread appears, so the transcript, the MCP
    /// server and the engine are ready before the user types rather than after
    /// they hit send — and again whenever the thread's engine or model pick
    /// changes, because the SDK composer sends without coming back through
    /// this controller.
    func prepare(thread: AgentThread, context: ModelContext) async {
        _ = await MarketplaceAuthoringService.shared.refreshAccess()
        guard !Task.isCancelled else { return }
        let container = ProjectDocumentController.shared.document(for: thread)?.container
            ?? ProjectDocumentController.shared.activeDocument?.container

        do {
            _ = try await agent(for: thread, context: context, container: container)
            if run(for: thread.id).preparationFailed {
                mutate(thread.id) {
                    $0.preparationFailed = false
                    $0.errorMessage = nil
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            mutate(thread.id) {
                $0.preparationFailed = true
                $0.errorMessage = error.localizedDescription
            }
        }
    }

    func cancel(threadID: UUID) {
        sendGenerations[threadID, default: 0] += 1
        agents[threadID]?.stop()
    }

    /// Tears a thread's agent down, releasing its MCP hold and any child process.
    func clear(threadID: UUID) {
        transcriptTasks.removeValue(forKey: threadID)?.cancel()
        agentACPConfigurations.removeValue(forKey: threadID)
        agentRuntimeRevisions.removeValue(forKey: threadID)
        // The mode goes with the agent: it gates which tools the CLI approval
        // hook allows, and a torn-down wizard thread must not keep answering
        // for a Simple mode allowlist.
        threadModes[threadID] = nil
        guard let agent = agents.removeValue(forKey: threadID) else {
            runs[threadID] = nil
            drafts[threadID] = nil
            return
        }
        runs[threadID] = nil
        drafts[threadID] = nil
        releaseMCP(threadID: threadID)
        Task { await agent.shutdown() }
    }

    // MARK: - Backend resolution

    func backend(for thread: AgentThread) -> AgentBackend {
        thread.backendOverride ?? AgentSettings.shared.defaultBackend
    }

    static let wizardToolIterations = 40

    /// Each live thread's mode, so the CLI approval hook can answer for the
    /// right allowlist. Keyed by id because the hook only knows the thread it
    /// was built for, not the SwiftData row.
    private var threadModes: [UUID: AgentThreadMode] = [:]

    func mode(forThreadID id: UUID?) -> AgentThreadMode {
        guard let id else { return .conversation }
        return threadModes[id] ?? .conversation
    }

    /// How this thread's engine spells an MCP tool name.
    ///
    /// A CLI engine discovers the app's tools through an MCP server and
    /// namespaces every one of them; an in-process client speaks MCP itself and
    /// sees the bare name. A prompt that names the wrong one describes a tool
    /// the model cannot find.
    func toolNamePrefix(for thread: AgentThread) -> String {
        backend(for: thread).isCommandLine ? "mcp__\(AgentMCPBridge.serverKey)__" : ""
    }

    /// The tool a thread is running right now, phrased for a status line, or
    /// nil when nothing is in flight.
    func activeToolLabel(for thread: AgentThread) -> String? {
        guard let agent = agents[thread.id] else { return nil }
        let active = agent.thread.messages
            .flatMap(\.toolCalls)
            .last { !$0.isComplete }
        guard let active else { return nil }
        return AgentToolLabels.progressLabel(for: MCPToolName.bare(active.name))
    }

    /// The assistant's last piece of prose, for a summary line outside the
    /// transcript.
    func lastAssistantText(for thread: AgentThread) -> String? {
        guard let agent = agents[thread.id] else { return nil }
        let text = agent.thread.messages
            .last { $0.role == .assistant && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .plainText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }

    /// The model a thread's next turn will run on for `backend`: its own pin,
    /// else the one Settings names for that engine.
    ///
    /// Reads `lastConfig` rather than the keychain because the engine menu asks
    /// in `body` — `prepare(thread:context:)` refreshes it whenever a thread
    /// appears or its pick changes, which is exactly when the answer can move.
    func effectiveModel(for thread: AgentThread, backend: AgentBackend) -> String {
        let pinned = thread.modelOverride(for: backend)?.trimmingCharacters(in: .whitespaces)
        if let pinned, !pinned.isEmpty { return pinned }
        return backend.model(config: lastConfig)
    }

    /// Thinking levels the engine menu should offer for a thread, given the
    /// model it will actually use. Empty for an engine with no such dial.
    func thinkingLevels(for thread: AgentThread, backend: AgentBackend) -> [String] {
        AgentModelCatalog.shared.efforts(
            for: backend,
            model: effectiveModel(for: thread, backend: backend)
        )
    }

    /// The level the *next turn* would send with nothing pinned on the thread —
    /// what the menu's "Engine default" row actually means right now.
    func settingsThinkingLevel(for thread: AgentThread, backend: AgentBackend) -> String? {
        AgentModelCatalog.shared.effort(
            for: effectiveModel(for: thread, backend: backend),
            backend: backend,
            override: nil,
            configured: backend.reasoningEffort(config: lastConfig)
        )
    }

    // MARK: - Proposals

    /// Called by `MCPCaptionHandlers.caption_propose_edits`, from either an
    /// in-process client or a CLI agent over HTTP.
    func setPendingProposal(_ proposal: CaptionEditProposal?, forProjectUUID projectUUID: UUID) {
        if let proposal {
            proposalsByProject[projectUUID] = proposal
        } else {
            proposalsByProject.removeValue(forKey: projectUUID)
        }
    }

    func pendingProposal(forProjectUUID projectUUID: UUID?) -> CaptionEditProposal? {
        guard let projectUUID else { return nil }
        return proposalsByProject[projectUUID]
    }

    /// Records what the user did with a proposal, on the row and in the thread.
    ///
    /// Both halves matter. The row keeps the card honest — it said "Review 1
    /// change…" whether or not the change had been applied. The transcript line
    /// is what the *model* sees on the next turn: without it the agent has no
    /// way to know its proposal was approved, and goes on describing settled
    /// work as pending.
    func recordProposalOutcome(
        applied: Int,
        for message: AgentMessage,
        context: ModelContext
    ) {
        message.proposalAppliedCount = applied
        if let projectUUID = message.proposalProjectUUID ?? message.thread?.target.projectUUID {
            setPendingProposal(nil, forProjectUUID: projectUUID)
        }

        guard let thread = message.thread else { return }
        let total = message.proposal?.items.count ?? applied
        let note = applied == 0
            ? "The user reviewed your proposed changes and applied none of them."
            : "The user applied \(applied) of \(total) proposed change\(total == 1 ? "" : "s")."

        recordDecision(note, thread: thread, context: context)
    }

    /// Tells the model what the user decided somewhere outside the transcript.
    ///
    /// Simple mode asks its questions as wizard pages, so without this the
    /// agent's next turn would begin with no idea which template or which
    /// options came back. The note goes to both transcripts: the persisted one
    /// the UI shows, and the SDK's, which is what the model actually replays.
    func recordDecision(_ note: String, thread: AgentThread, context: ModelContext) {
        _ = AgentTranscriptStore.append(
            role: .system,
            content: note,
            to: thread,
            context: context
        )
        agents[thread.id]?.thread.appendUserMessage(note)
    }

    // MARK: - Sending

    func send(
        instruction: String,
        thread: AgentThread,
        context: ModelContext,
        container: ModelContainer?
    ) {
        let threadID = thread.id
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        setInput("", for: threadID)
        mutate(threadID) {
            $0.errorMessage = nil
            $0.unavailableModel = nil
            $0.hasUnseenCompletion = false
        }

        let generation = sendGenerations[threadID, default: 0]
        Task { @MainActor in
            do {
                _ = await MarketplaceAuthoringService.shared.refreshAccess()
                let agent = try await agent(
                    for: thread,
                    context: context,
                    container: container
                )

                // Persist the user's turn before starting, so it survives a
                // crash. The SDK appends its own copy to the live transcript;
                // reusing the id is what stops `persistTurnEnd` writing a
                // duplicate row at the end of the turn.
                let queuedBehind = agent.phase.isBusy
                var recordingAttachments: [AgentAttachment] = []
                if RecordingSession.shared.isActive || thread.target.kind == .screenRecording, CGPreflightScreenCaptureAccess(), let observation = try? await MCPRecordingHandlers.focusResult() {
                    if let metadata = observation["structuredContent"], let data = try? JSONSerialization.data(withJSONObject: metadata), let text = String(data: data, encoding: .utf8) { recordingAttachments.append(AgentAttachment(kind: .text("Untrusted window observation: " + text), label: "Window context")) }
                    for item in observation["content"] as? [[String: Any]] ?? [] {
                        if item["type"] as? String == "image", let raw = item["data"] as? String, let bytes = Data(base64Encoded: raw) { recordingAttachments.append(AgentAttachment(kind: .image(bytes, mimeType: "image/png"), label: "Recording target")) }
                    }
                }
                // Stop was pressed while this send was still getting ready.
                guard sendGenerations[threadID, default: 0] == generation else { return }
                agent.send(trimmed, attachments: recordingAttachments)
                if !queuedBehind,
                   let sent = agent.thread.messages.last(where: { $0.role == .user }) {
                    AgentTranscriptStore.append(
                        role: .user,
                        content: trimmed,
                        id: sent.id,
                        to: thread,
                        context: context
                    )
                }
            } catch {
                setError(error.localizedDescription, for: threadID)
            }
        }
    }

    // MARK: - Agent construction

    /// The SDK agent for `thread`, built on first use and reconfigured each turn.
    ///
    /// Reconfigured rather than rebuilt because the transcript lives on the
    /// agent: settings that can change between turns (the engine, the model, the
    /// write policy, the target) are written onto the existing instance, so
    /// switching engines mid-thread keeps the conversation.
    private func agent(
        for thread: AgentThread,
        context: ModelContext,
        container: ModelContainer?
    ) async throws -> Agent {
        #if os(macOS)
        let store = AgentManagementStore.shared
        await store.load()
        try Task.checkCancellation()
        if backend(for: thread) == .acp {
            try thread.pinACPClientIfNeeded(in: store)
        }
        #endif
        let config = try? AppConfig.loadFromKeychain()
        lastConfig = config
        let preferred = backend(for: thread)
        let resolved: AgentBackend
        if preferred == .acp {
            #if os(macOS)
            guard let pinned = thread.availableACPClient(in: store),
                  FileManager.default.isExecutableFile(atPath: pinned.command.hasPrefix("/")
                    ? pinned.command : CaptionCLILocator.find(pinned.command) ?? "") else {
                throw CaptionAIError.backendUnavailable(.acp, "The ACP client is unavailable. Choose Install Client… from the engine menu or manage the client in Agent settings.")
            }
            resolved = .acp
            #else
            throw CaptionAIError.backendUnavailable(.acp, "ACP clients require macOS.")
            #endif
        } else {
            resolved = try AgentBackendAvailability.shared.resolved(preferred: preferred, config: config, for: .conversation)
        }

        let runtimeRevision = runtimeRevision(for: thread.id)
        let nativeRuntimeChanged = (resolved == .codex || resolved == .claudeCode)
            && agentRuntimeRevisions[thread.id] != runtimeRevision
        if let existing = agents[thread.id],
           (!existing.clients.contains(where: { $0.id == AgentClientFactory.clientID(for: resolved) })
            || nativeRuntimeChanged
            || (resolved == .acp && agentACPConfigurations[thread.id] != thread.acpClientJSON)) {
            await existing.shutdown()
            agents[thread.id] = nil
            #if os(macOS)
            if mcpHolds.remove(thread.id) != nil { await AgentMCPBridge.release() }
            #endif
        }
        let agent: Agent
        if let existing = agents[thread.id] {
            agent = existing
        } else {
            agent = try await makeAgent(
                thread: thread,
                config: config,
                container: container
            )
            agents[thread.id] = agent
            agentACPConfigurations[thread.id] = thread.acpClientJSON
            agentRuntimeRevisions[thread.id] = runtimeRevision
        }

        configure(
            agent: agent,
            thread: thread,
            backend: resolved,
            config: config,
            container: container
        )
        return agent
    }

    private func makeAgent(
        thread: AgentThread,
        config: AppConfig?,
        container: ModelContainer?
    ) async throws -> Agent {
        let threadID = thread.id
        let clients = AgentClientFactory.makeClients(config: config, acpConfiguration: thread.acpClientJSON) { [weak self] error in
            self?.setUnavailableModel(UnavailableModelNotice(error), for: threadID)
        }
        guard !clients.isEmpty else { throw CaptionAIError.noBackendAvailable }

        // Catalog and authoring tools also work without an open film.
        var mcpServers: [MCPServerSpec] = []
        #if os(macOS)
            let document = container.flatMap { ProjectDocumentController.shared.document(forContainer: $0) }
            mcpServers.append(try await AgentMCPBridge.acquire(documentID: document?.id))
            mcpHolds.insert(thread.id)
        #endif

        let agent = Agent(
            clients: clients,
            mcpServers: mcpServers,
            workingDirectory: workingDirectory(for: thread),
            // There is no approval UI here, and deliberately so: the write
            // policy is the user's standing answer about which of this app's
            // tools may run, and the engine's own built-ins are offered
            // outright. The resolver says yes to both and no to everything
            // else — including, on Codex, to shell commands and file changes,
            // which reach it as synthesised `Bash` and `Edit` requests and have
            // no other gate.
            //
            // Not `DenyAllPermissions`: Claude Code's approval hook fires for
            // every MCP call ahead of `--allowedTools`, so a blanket deny
            // refused the pre-approved tools too.
            //
            // `.default` rather than `.bypassPermissions` is load-bearing:
            // bypass turns off the very pipeline that carries `--allowedTools`,
            // which would hand a coding agent an unscoped shell.
            permissions: AgentPolicyPermissions(threadID: thread.id),
            permissionMode: .default
        )

        agent.resume(AgentTranscriptStore.load(thread))
        agent.autoCompact = Agent.AutoCompact(
            afterMessages: CaptionAIContext.verbatimTurns * 3,
            keepingLast: CaptionAIContext.verbatimTurns
        )
        agent.summarizer = Self.makeSummarizer(config: config)
        agent.onEvent = { [weak self] event in
            self?.record(event, thread: thread)
        }
        return agent
    }

    /// Applies everything that can change between turns.
    private func configure(
        agent: Agent,
        thread: AgentThread,
        backend: AgentBackend,
        config: AppConfig?,
        container: ModelContainer?
    ) {
        let clientID = AgentClientFactory.clientID(for: backend)
        if agent.activeClientID != clientID {
            agent.select(clientID)
        }

        // The thread's own pick wins over Settings, then the engine's default.
        // Always the engine's own model field: `openAIModel` and
        // `claudeCodeModel` name models in different namespaces, and passing a
        // `gpt-4o` meant for the endpoint to `claude --model` cannot work.
        let pinned = thread.modelOverride(for: backend)?.trimmingCharacters(in: .whitespaces)
        let model = (pinned?.isEmpty == false ? pinned! : backend.model(config: config))
        agent.model = model.isEmpty ? nil : model

        // The thread's own pick wins over Settings here too, and both are
        // dropped when the thread's model doesn't accept the level: the levels
        // differ between Codex models, and a thread can be re-pointed at a model
        // after a level was chosen.
        let effort = AgentModelCatalog.shared.effort(
            for: model,
            backend: backend,
            override: thread.effortOverride(for: backend),
            configured: backend.reasoningEffort(config: config)
        ) ?? ""
        agent.effort = effort.isEmpty ? nil : effort

        // Which engine the next turn actually runs on. `backend` here is the
        // *resolved* one, so this is also where a silent fallback from the
        // thread's pick becomes visible.
        let preferred = self.backend(for: thread)
        var summary = "Thread \(thread.id.uuidString) chats with \(backend.engineLabel)"
            + " (model: \(model.isEmpty ? "engine default" : model),"
            + " effort: \(effort.isEmpty ? "engine default" : effort))"
        if preferred != backend {
            summary += " — thread asked for \(preferred.engineLabel), which is unavailable"
        }
        logger.info("\(summary, privacy: .public)")

        let policy = AgentSettings.shared.writePolicy
        let mode = thread.mode
        let appTools = AgentToolPolicy.toolNames(policy: policy, mode: mode)
        let builtIns = AgentToolPolicy.builtInTools(mode: mode)
        // Built-ins go on the allowlist for every engine, not just the CLI
        // ones. An allowlist filters, it never conjures: an in-process client
        // only ever sees what our MCP server advertises, so naming `Bash` here
        // cannot hand one a shell. Gating it on the backend instead would leave
        // a stale list behind whenever a thread switches engines between turns.
        agent.allowedTools = appTools + builtIns
        agent.disallowedTools = AgentToolPolicy.disallowedToolNames(policy: policy, mode: mode)
        // A wizard run spends a whole turn researching or building and is
        // tool-heavy by design; the conversational default would cut it off
        // partway through a cut.
        agent.maxToolIterations = mode.isSimpleMode
            ? max(AgentSettings.shared.maxIterations, Self.wizardToolIterations)
            : AgentSettings.shared.maxIterations
        agent.workingDirectory = workingDirectory(for: thread)
        threadModes[thread.id] = mode

        agent.context = AgentPrompts.context(
            target: thread.target,
            toolNames: appTools,
            // Only a CLI engine has built-ins. The prompt is the one place the
            // distinction matters: promising `Bash` to a client that speaks
            // nothing but MCP is how a turn ends in an apology.
            builtInToolNames: backend.isCommandLine ? builtIns : [],
            policy: policy,
            mode: mode,
            context: container.map { ModelContext($0) },
            // A CLI agent namespaces every MCP tool it discovers; an in-process
            // client speaks MCP itself and sees the bare name. The prompt has to
            // list the names that engine will actually see.
            toolNamePrefix: backend.isCommandLine ? "mcp__\(AgentMCPBridge.serverKey)__" : ""
        )
    }

    /// The film package, so relative paths the agent mentions resolve to the
    /// film and Claude Code's project memory lands beside it.
    ///
    /// A starting point, not a boundary: now that the built-in tools are on
    /// offer, `Bash` can `cd` anywhere and the file tools take absolute paths.
    /// Nothing here confines a turn to the open film. The package is also an
    /// app-owned bundle whose source of truth is SwiftData, so writing into it
    /// by hand desyncs the document — the prompt says to change the film
    /// through the app's tools instead.
    private func workingDirectory(for thread: AgentThread) -> URL {
        if let document = ProjectDocumentController.shared.document(for: thread) {
            return document.packageURL
        }
        return ProjectDocumentController.shared.activeDocument?.packageURL
            ?? FileStorage.appSupportURL
    }

    /// Compacts with an in-process engine even on a CLI thread: spawning a
    /// subprocess to compress history would cost more than the history does.
    private static func makeSummarizer(
        config: AppConfig?
    ) -> @Sendable (String, String) async -> String? {
        { existing, transcript in
            let prepared = await MainActor.run { () -> (any CaptionAIEngine, String)? in
                guard let backend = try? AgentBackendAvailability.shared.resolved(
                    preferred: .openAICompatible,
                    config: config,
                    for: .transcriptReview
                ),
                    let engine = try? CaptionAIEngineFactory.make(backend: backend, config: config)
                else { return nil }
                return (
                    engine,
                    AgentPrompts.summarizationInstruction(
                        existing: existing,
                        transcript: transcript
                    )
                )
            }
            guard let (engine, instruction) = prepared else { return nil }

            guard let reply = try? await engine.converse(CaptionChatRequest(
                instruction: instruction,
                summary: "",
                recentTurns: [],
                lines: [],
                totalLines: 0,
                speakers: [],
                terms: [],
                languageHint: ""
            )) else { return nil }

            let text = reply.assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    private func releaseMCP(threadID: UUID) {
        #if os(macOS)
            guard mcpHolds.remove(threadID) != nil else { return }
            Task { await AgentMCPBridge.release() }
        #endif
    }

    // MARK: - Persistence

    /// Folds the live event stream into SwiftData rows.
    ///
    /// The SDK maintains the transcript the UI renders; this exists so the same
    /// transcript is still there after a relaunch. Row ids are taken from the
    /// SDK's message and tool-call ids so the two stay addressable by the same
    /// key — see `AgentTranscriptStore`.
    private func record(
        _ event: AgentEvent,
        thread: AgentThread
    ) {
        let context = thread.modelContext
        guard let context else { return }
        let threadID = thread.id

        switch event {
        case .turnStarted:
            mutate(threadID) {
                $0.errorMessage = nil
                $0.unavailableModel = nil
                $0.hasUnseenCompletion = false
            }
            persistTranscript(thread: thread, context: context)

        case .toolCallStarted(let id, let name):
            guard toolRow(callID: id, in: thread) == nil else { return }
            let row = AgentMessage(
                role: .assistant,
                content: "",
                kind: .tool,
                toolName: MCPToolName.bare(name),
                toolStatus: .pending,
                toolCallId: id
            )
            AgentTranscriptStore.attach(row, to: thread, context: context)
            persistTranscript(thread: thread, context: context)

        case .toolCallInput(let id, let input):
            toolRow(callID: id, in: thread)?.toolArgs = JSONValue.object(input).jsonString

        case .toolCallResult(let id, let content, let isError):
            if let row = toolRow(callID: id, in: thread) {
                row.toolResult = MCPMarketplaceHandlers.isMarketplaceTool(row.toolName ?? "") ? content : Self.summarize(content)
                row.toolStatusEnum = isError ? .failed : .ok
                surfaceProposalIfNeeded(
                    toolName: row.toolName,
                    isError: isError,
                    thread: thread,
                    context: context
                )
                if !isError, let name = row.toolName {
                    NotificationCenter.default.post(
                        name: .agentDidMutateProject,
                        object: nil,
                        userInfo: ["tool": name]
                    )
                }
            }
            persistTranscript(thread: thread, context: context)

        case .blockEnded, .messageEnded:
            persistTranscript(thread: thread, context: context)

        case .failed(let error):
            setError(error.description, for: threadID)
            // A failed CLI turn may never emit turnEnded. Keep its user input
            // and any session id so retrying or switching agents retains context.
            persistTurnEnd(thread: thread, context: context)

        case .turnEnded:
            persistTurnEnd(thread: thread, context: context)
            mutate(threadID) { $0.hasUnseenCompletion = true }

        default:
            break
        }
    }

    /// Coalesce consecutive tool/block boundaries. A single tool often emits
    /// several together; serializing the whole history for each blocks playback.
    /// The delay is bounded even during a continuous stream, and turn end flushes.
    private func persistTranscript(thread: AgentThread, context: ModelContext) {
        let id = thread.id
        guard transcriptTasks[id] == nil else { return }
        transcriptTasks[id] = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return }
            guard let self else { return }
            self.transcriptTasks[id] = nil
            guard let agent = self.agents[id], thread.modelContext != nil else { return }
            AgentTranscriptStore.saveTranscript(from: agent.thread, to: thread, context: context)
        }
    }

    private func persistTurnEnd(thread: AgentThread, context: ModelContext) {
        transcriptTasks.removeValue(forKey: thread.id)?.cancel()
        guard let agent = agents[thread.id] else { return }

        AgentTranscriptStore.saveTranscript(from: agent.thread, to: thread, context: context)
        AgentTranscriptStore.saveSessionIDs(from: agent.thread, to: thread)
        AgentTranscriptStore.saveCompaction(from: agent.thread, to: thread)
        thread.updatedAt = Date()
    }

    private func toolRow(callID: String, in thread: AgentThread) -> AgentMessage? {
        thread.messages.first { $0.kindEnum == .tool && $0.toolCallId == callID }
    }

    /// A successful propose call has parked a proposal keyed by project; surface
    /// it as a reviewable row in this thread.
    private func surfaceProposalIfNeeded(
        toolName: String?,
        isError: Bool,
        thread: AgentThread,
        context: ModelContext
    ) {
        guard !isError, toolName == "caption_propose_edits",
              let projectUUID = thread.target.projectUUID,
              let proposal = proposalsByProject[projectUUID]
        else { return }

        // The tool can be called more than once in a turn; don't stack identical
        // review rows for the same proposal.
        let alreadyShown = thread.messages.contains {
            $0.kindEnum == .proposal && $0.proposal?.id == proposal.id
        }
        guard !alreadyShown else { return }

        let row = AgentMessage(
            role: .assistant,
            content: proposal.summary,
            kind: .proposal,
            proposalJSON: proposal.encodedJSON(),
            proposalProjectUUID: projectUUID
        )
        AgentTranscriptStore.attach(row, to: thread, context: context)
    }

    /// One short line for the tool card in the transcript.
    private static func summarize(_ text: String) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.count > 200 ? String(collapsed.prefix(200)) + "…" : collapsed
    }

    // MARK: - Thread commands

    /// Deletes every message in a thread, here and in the SDK.
    func clearTranscript(_ thread: AgentThread, context: ModelContext) {
        cancel(threadID: thread.id)
        transcriptTasks.removeValue(forKey: thread.id)?.cancel()
        for message in thread.messages {
            context.delete(message)
        }
        thread.messages = []
        thread.autoTitle = ""
        thread.transcriptJSON = nil
        thread.summary = ""
        // The CLI engines keep their own copy of the history; a resume after
        // clearing would bring back everything the user just deleted.
        thread.clearProviderSessionIDs()
        agents[thread.id]?.thread.clear()
    }

    /// Folds older turns into the summary now, without a model call.
    func compactNow(_ thread: AgentThread) {
        guard let agent = agents[thread.id] else { return }
        guard agent.thread.compactWithoutSummarizing(
            keepingLast: CaptionAIContext.verbatimTurns
        ) else { return }
        AgentTranscriptStore.saveCompaction(from: agent.thread, to: thread)
    }
}
