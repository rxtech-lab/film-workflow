import Foundation
import RxAgentSDK

/// How much the agent is allowed to change without asking.
nonisolated enum AgentWritePolicy: String, CaseIterable, Identifiable, Sendable {
    /// Tools that write captions in place are withheld, so caption edits have to
    /// go through `caption_propose_edits` and land in the review sheet.
    case review
    /// Everything is exposed. The agent can write captions directly.
    case direct

    var id: String { rawValue }
}

/// Which MCP tools an agent thread may call.
///
/// The rule is deliberately simple: **every thread sees every tool, regardless
/// of which tab it was opened from or what it targets.** That is the point of
/// the system-wide window — a thread opened from Music can fix a caption, and a
/// caption thread can read a Remotion composition. The thread's target only
/// shapes the system prompt (see `AgentTargetResolver.promptBlock`), it does not
/// gate capability.
///
/// The one exception is the write policy. Under `.review`, tools that mutate
/// captions in place are withheld so the agent's only route to changing a
/// caption is `caption_propose_edits`, which queues a proposal for the user to
/// approve. This is the same guarantee the old caption-only CLI allowlist gave,
/// preserved now that the allowlist itself is gone.
@MainActor
enum AgentToolPolicy {

    /// Tools withheld under `.review` because they write captions immediately.
    ///
    /// `caption_transcribe` is here for the same reason as `caption_update_segment`:
    /// it replaces every caption on the item, which is the largest destructive
    /// edit in the app and not something to do without being asked.
    static let reviewWithheld: Set<String> = [
        "caption_update_segment",
        "caption_transcribe",
    ]

    /// Tools never offered to the agent under any policy.
    ///
    /// Deleting footage or a folder is not something a conversational agent
    /// should be one hallucinated argument away from; the user has a delete
    /// button in the library.
    static let alwaysWithheld: Set<String> = [
        "footage_delete",
        "folder_delete",
    ]

    static func descriptors(policy: AgentWritePolicy) -> [MCPToolDescriptor] {
        let withheld = withheldNames(policy: policy)
        return MCPToolRegistry.allDescriptors().filter { !withheld.contains($0.name) }
    }

    static func toolNames(policy: AgentWritePolicy) -> [String] {
        descriptors(policy: policy).map(\.name)
    }

    static func withheldNames(policy: AgentWritePolicy) -> Set<String> {
        switch policy {
        case .review: alwaysWithheld.union(reviewWithheld)
        case .direct: alwaysWithheld
        }
    }

    static func allows(_ name: String, policy: AgentWritePolicy) -> Bool {
        if isBuiltIn(name) { return true }
        guard !withheldNames(policy: policy).contains(name) else { return false }
        return !MCPMarketplaceHandlers.adminNames.contains(name)
            || MarketplaceAuthoringService.shared.canAuthor
    }

    // MARK: - Built-in engine tools

    /// A CLI engine's own tools, offered alongside the app's MCP surface.
    ///
    /// These belong to the `claude` and `codex` processes, not to us: they are
    /// not in `MCPToolRegistry`, so every other rule in this file — the write
    /// policy, the admin check — is about names that
    /// can never appear here. They are decided in one place, ``isBuiltIn``.
    ///
    /// The list has to be exhaustive rather than indicative. `--allowedTools`
    /// is a complete enumeration of what is pre-approved, so a built-in left
    /// off it is a tool the model can see and cannot use — which reads to the
    /// user as the agent refusing to do its job.
    static let builtInTools: [String] = [
        "Bash", "BashOutput", "KillShell",
        "Edit", "MultiEdit", "Write", "NotebookEdit",
        "Read", "Glob", "Grep", "LS",
        "WebFetch", "WebSearch",
        "Task", "Agent", "TaskOutput",
        // Bookkeeping the CLI drives itself. Cheap to allow, and a refused
        // `TodoWrite` costs a wasted turn for nothing.
        "TodoRead", "TodoWrite", "ExitPlanMode", "AskUserQuestion",
    ]

    private static let builtInToolNames: Set<String> = Set(builtInTools)

    static func isBuiltIn(_ name: String) -> Bool {
        builtInToolNames.contains(name)
    }

    /// Everything a turn may call: the MCP tools the policy exposes, plus the
    /// engine's own built-ins when it has any.
    static func allowedToolNames(
        policy: AgentWritePolicy,
        includeBuiltIns: Bool
    ) -> [String] {
        toolNames(policy: policy)
            + (includeBuiltIns ? builtInTools : [])
    }

    /// The MCP tools withheld from a turn.
    ///
    /// Built-ins are no longer added here. They used to be, as the structural
    /// half of a guarantee the prompt only asked for; the app now offers them
    /// deliberately, so the withholding that remains is the write policy's.
    static func disallowedToolNames(policy: AgentWritePolicy) -> [String] {
        Array(withheldNames(policy: policy))
    }
}

/// Answers a CLI agent's approval hook the way the allowlist already did.
///
/// Claude Code runs the `PreToolUse` hook for `Bash`, `Edit`, `Write`,
/// `MultiEdit` and every `mcp__*` call *before* it consults `--allowedTools`,
/// so a deny from the hook overrides the pre-approval and the model sees "the
/// user declined this tool call" for a tool the user never got asked about.
/// This resolver closes that gap: a tool the current write policy exposes is
/// allowed without a prompt (the policy is the user's standing answer), and
/// anything else is refused with a reason the model can act on rather than a
/// silent no.
///
/// It is also the *only* gate on Codex, which ignores `allowedTools` and
/// `disallowedTools` entirely and asks about a shell command or a file change
/// as a synthesised `Bash` or `Edit` request.
///
/// Reads the policy on every call rather than capturing it, so flipping
/// Settings › Write policy mid-conversation applies to the next tool call.
struct AgentPolicyPermissions: PermissionResolving {
    func resolve(_ request: PermissionRequest) async -> PermissionDecision {
        let bare = MCPToolName.bare(request.toolName)
        let allowed = await MainActor.run {
            AgentToolPolicy.allows(bare, policy: AgentSettings.shared.writePolicy)
        }
        if allowed { return .allow }
        return .denyWithReason(
            reason: "\(bare) is not available in this conversation. "
                + "Use the tools listed in the system prompt instead."
        )
    }
}
