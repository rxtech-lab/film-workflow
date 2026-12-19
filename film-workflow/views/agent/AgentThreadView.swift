import RxAgentSDK
import SwiftData
import SwiftUI
#if os(macOS)
import RxAgentManagement
#endif
import TipKit

/// One thread's transcript and composer.
///
/// Use the SDK transcript directly so the film composer can render inline
/// attachments for preset mentions while preserving native scroll behavior.
struct AgentThreadView: View {
    @Bindable var thread: AgentThread
    let targets: [AgentTargetOption]

    @Environment(\.modelContext) private var modelContext
    @Environment(AgentController.self) private var controller

    /// The proposal row being reviewed. The row, not its decoded proposal, so
    /// applying can write the outcome back onto it.
    @State private var reviewingRow: AgentMessage?
    @State private var showClearConfirm = false
    @State private var installingClient = false
    @State private var composerHeight: CGFloat = 0
    @State private var isAtBottom = true
    @State private var scrollToBottom = false
    @State private var sendCount = 0

    private var threadID: UUID { thread.id }
    private var run: AgentController.Run { controller.run(for: threadID) }

    private var availableACPClientID: String {
        #if os(macOS)
        if controller.backend(for: thread) == .acp {
            return thread.availableACPClient(in: .shared)?.id ?? ""
        }
        #endif
        return ""
    }

    var body: some View {
        Group {
            if let agent = controller.agent(for: thread), !run.preparationFailed {
                chat(agent)
            } else {
                placeholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !controller.isRunning(threadID) {
                TipView(FilmWorkflowTips.AgentComposerTip())
                    .padding(.horizontal, 16)
            }
            if let error = run.errorMessage {
                errorBar(error)
            }
        }
        .confirmationDialog(
            "Clear this conversation?",
            isPresented: $showClearConfirm,
            titleVisibility: .visible
        ) {
            Button("Clear", role: .destructive) {
                controller.clearTranscript(thread, context: modelContext)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your projects are not affected.")
        }
        .sheet(item: $reviewingRow) { row in
            reviewSheet(row)
        }
        #if os(macOS)
        .sheet(isPresented: $installingClient) { AgentInstallCatalogView() }
        #endif
        // The error bar already carries the same sentence, so this is not
        // about telling the user twice: the bar cannot open Settings, and a
        // thread pointed at a model the account can't use fails every turn
        // until someone does.
        .unavailableModelAlert(
            Binding(
                get: { controller.run(for: threadID).unavailableModel },
                set: { controller.setUnavailableModel($0, for: threadID) }
            )
        )
        // One preparation task covers engine, model and ACP configuration changes together.
        .task(id: [thread.id.uuidString, controller.backend(for: thread).rawValue, thread.modelOverridesJSON ?? "",
                   thread.acpClientJSON ?? "", availableACPClientID, String(controller.runtimeRevision(for: threadID))]) {
            await controller.prepare(thread: thread, context: modelContext)
        }
        .onAppear { controller.markSeen(threadID) }
        .onChange(of: controller.isRunning(threadID)) { _, streaming in
            guard !streaming else { return }
            controller.markSeen(threadID)
        }
    }

    // MARK: - Chat

    private func chat(_ agent: Agent) -> some View {
        let permissions = agent.permissions as? InteractivePermissionCoordinator
        return AgentTranscriptList(
            items: transcript(agent),
            isStreaming: agent.phase.isBusy,
            shouldScrollToBottom: scrollToBottom,
            bottomInset: composerHeight,
            isAtBottom: $isAtBottom,
            rowPadding: AgentTheme.filmStudio.rowPadding,
            accessoryContent: { accessory in
                if accessory.kind == .streamingIndicator {
                    AgentStreamingIndicator(isStreaming: agent.phase.isBusy, usage: agent.thread.usage)
                }
            },
            rowContent: { item in
                AgentMessageRow(item: item, thread: thread) { row in
                    reviewingRow = row
                }
            }
        )
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            FilmAgentComposer(
                agent: agent,
                targets: targets,
                draft: Binding(
                    get: { controller.input(for: threadID) },
                    set: { controller.setInput($0, for: threadID) }
                ),
                height: $composerHeight,
                runCommand: run,
                didSend: { sendCount += 1 }
            ) {
                engineMenu
                AgentThinkingMenu(thread: thread)
            }
        }
        .task(id: sendCount) {
            // The transcript responds to each rising edge, including repeated sends.
            guard sendCount > 0 else { return }
            scrollToBottom = false
            try? await Task.sleep(for: .milliseconds(20))
            if !Task.isCancelled { scrollToBottom = true }
        }
        .task { await agent.refreshClientOptions() }
        .sheet(item: Binding(get: { permissions?.pending }, set: { _ in })) { request in
            AgentPermissionSheet(request: request) { permissions?.respond($0) }
                .interactiveDismissDisabled()
        }
        .agentTheme(.filmStudio)
    }

    private func transcript(_ agent: Agent) -> [AgentTranscriptItem] {
        var items = AgentTranscriptItem.items(for: agent.thread.messages, transientGroupMinSize: 2)
        let usage = agent.thread.usage
        if !items.isEmpty, agent.phase.isBusy || (usage?.inputTokens ?? 0) + (usage?.outputTokens ?? 0) > 0 {
            items.append(.accessory(.streamingIndicator))
        }
        return items
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Ask for changes in plain language.")
                .font(.callout)
            Text("""
            “merge captions 12 and 13”, “make the title yellow and slow the fade”, \
            “put the narration under the video and render it”, “export the captions as SRT”.
            """)
            .font(.caption)
            .foregroundStyle(.secondary)
            Text("Type @ to pick a preset or footage, / for commands.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            #if os(macOS)
            engineMenu
                .padding(.top, 4)
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(20)
    }

    private var engineMenu: some View {
        AgentEngineMenu(thread: thread) { installingClient = true }
    }

    private func errorBar(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                controller.setError(nil, for: threadID)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
        .background(.background)
        .overlay(alignment: .bottom) { Divider() }
    }

    // MARK: - Completions

    private func run(_ command: AgentSlashCommand) {
        switch command {
        case .new:
            let fresh = AgentThread.startingFromLastPick(target: thread.target)
            modelContext.insert(fresh)
        case .clear:
            showClearConfirm = true
        case .compact:
            controller.compactNow(thread)
        case .stop:
            controller.cancel(threadID: threadID)
        }
    }

    // MARK: - Review sheet

    @ViewBuilder
    private func reviewSheet(_ row: AgentMessage) -> some View {
        // The row's own project, falling back to the thread's target for rows
        // written before that was recorded. A thread can retarget mid-life, and
        // the changes still belong to the project they were proposed against.
        if let proposal = row.proposal,
           let uuid = row.proposalProjectUUID ?? thread.target.projectUUID,
           let documentContext = ProjectDocumentController.shared
               .document(for: thread)?.container.mainContext,
           let project = try? MCPCaptionHandlers.fetchCaption(
               id: uuid.uuidString,
               context: documentContext
           )
        {
            CaptionAIReviewSheet(project: project, proposal: proposal) { applied in
                controller.recordProposalOutcome(
                    applied: applied,
                    for: row,
                    context: modelContext
                )
            }
        } else {
            // Sized and dismissable: a bare `ContentUnavailableView` in a sheet
            // collapses to an almost empty panel with no way out of it.
            VStack(spacing: 16) {
                ContentUnavailableView(
                    "Caption Project Unavailable",
                    systemImage: "captions.bubble",
                    description: Text("The project these changes apply to is no longer available.")
                )
                Button("Close") { reviewingRow = nil }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            .frame(minWidth: 360, minHeight: 260)
        }
    }
}

// MARK: - Slash commands

enum AgentSlashCommand: String, CaseIterable, Identifiable {
    case new
    case clear
    case compact
    case stop

    var id: String { rawValue }
    var command: String { "/\(rawValue)" }

    var summary: String {
        switch self {
        case .new: "Start a new thread"
        case .clear: "Delete every message in this thread"
        case .compact: "Fold older turns into the summary now"
        case .stop: "Stop the running turn"
        }
    }

    var systemImage: String {
        switch self {
        case .new: "square.and.pencil"
        case .clear: "trash"
        case .compact: "arrow.down.right.and.arrow.up.left"
        case .stop: "stop.fill"
        }
    }
}


// MARK: - Theme

extension AgentTheme {
    /// The agent window's look.
    ///
    /// Both grounds are clear so the conversation sits directly on the window's
    /// own material rather than on a slab of its own — the composer already
    /// floats over the transcript, and a second opaque layer behind it flattens
    /// that back out.
    static let filmStudio: AgentTheme = {
        var theme = AgentTheme.compact
        theme.background = .clear
        theme.listBackground = .clear
        return theme
    }()
}
