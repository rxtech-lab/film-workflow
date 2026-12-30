import RxAgentSDK
import SwiftUI
import UniformTypeIdentifiers

/// Keep editable tokens in the per-thread draft. Expand them only at the SDK
/// boundary, so immediate, queued and steered turns get the same directions.
extension AgentPreset {
    static func send(_ draft: String, to agent: Agent) {
        let attachments = agent.draftAttachments
        agent.draftAttachments = []
        agent.send(agentText(draft), attachments: attachments)
    }
}

struct FilmAgentComposer<Accessories: View>: View {
    let agent: Agent
    let targets: [AgentTargetOption]
    @Binding var draft: String
    @Binding var height: CGFloat
    let runCommand: (AgentSlashCommand) -> Void
    let didSend: () -> Void
    @ViewBuilder let accessories: () -> Accessories

    @State private var selection = NSRange(location: 0, length: 0)
    @State private var editorHeight: CGFloat = 44
    @State private var filter: AgentSuggestion.Filter = .all
    @State private var highlighted = 0
    @State private var dismissedQuery: AgentComposerQuery?
    @State private var expanded = false
    @State private var attachmentError: String?

    private var acceptsAttachments: Bool { agent.activeClient.capabilities.contains(.attachments) }
    private var history: [String] {
        agent.thread.messages.compactMap { message in
            guard message.role == .user, !message.plainText.isEmpty else { return nil }
            return AgentPreset.editorText(AgentPreset.draftText(message.plainText))
        }
    }

    private var query: AgentComposerQuery? {
        let caret = expanded ? selection : NSRange(location: draft.utf16.count, length: 0)
        let current = AgentComposerQuery(draft: draft, selection: caret)
        return current == dismissedQuery ? nil : current
    }

    var body: some View {
        VStack(spacing: 0) {
            if !expanded { suggestions }
            VStack(spacing: 0) {
                AgentQueuedTurns(agent: agent)
                presetRow
                    .padding(.horizontal, 10)
                AgentComposer(
                    text: Binding(get: { AgentPreset.editorText(draft) }, set: {
                        dismissedQuery = nil
                        draft = AgentPreset.portableText($0)
                    }),
                    agent: agent,
                    attachments: agent.draftAttachments,
                    isStreaming: agent.phase.isBusy,
                    placeholder: String(localized: "Ask the agent…  @ presets  / commands"),
                    history: history,
                    onSend: { _ = handle(.submit) },
                    onStop: { agent.stop() },
                    onAddAttachments: acceptsAttachments ? { agent.draftAttachments.append(contentsOf: $0) } : nil,
                    onRemoveAttachment: { item in agent.draftAttachments.removeAll { $0.id == item.id } }
                ) {
                    Button("Expand draft", systemImage: "arrow.up.left.and.arrow.down.right") {
                        selection = NSRange(location: draft.utf16.count, length: 0)
                        expanded = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .help("Expand draft")
                    accessories()
                }
                .agentToolbar(.visible)
                .onKeyPress(.tab) { handle(.tab) ? .handled : .ignored }
                .onKeyPress(.upArrow) { handle(.up) ? .handled : .ignored }
                .onKeyPress(.downArrow) { handle(.down) ? .handled : .ignored }
                .onKeyPress(.escape) { handle(.escape) ? .handled : .ignored }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 + 8 }
        }
        .padding(.horizontal, 4)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .onChange(of: query) { previous, current in
            highlighted = 0
            if previous?.range.location != current?.range.location { filter = .all }
        }
        .onChange(of: filter) { highlighted = 0 }
        .sheet(isPresented: $expanded) { expandedDraft }
        .alert("Attachment Error", isPresented: Binding(
            get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } }
        )) {
            Button("OK") { attachmentError = nil }
        } message: {
            Text(attachmentError ?? "")
        }
    }

    @ViewBuilder private var suggestions: some View {
        let items = query?.suggestions(targets: targets, filter: filter) ?? []
        if !items.isEmpty || (query?.trigger == "@" && filter != .all) {
            AgentSuggestionPicker(
                items: items, showCategories: query?.trigger == "@", hasFootage: !targets.isEmpty,
                filter: $filter, highlighted: $highlighted, choose: choose
            )
            .padding(.horizontal, 8)
        }
    }

    /// The SDK field is plain text. Keep the full TextKit chip editor available
    /// for longer drafts, with the same tokens, attachments and completions.
    private var expandedDraft: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                AgentFileAttachmentRow(agent: agent)
                presetRow
                AgentPresetEditor(
                    text: $draft, selection: $selection, height: $editorHeight, completionsVisible: query != nil,
                    acceptsAttachments: acceptsAttachments,
                    onAddAttachments: { agent.draftAttachments.append(contentsOf: $0) },
                    onError: { attachmentError = $0 },
                    onCommand: { command in
                        if command == .submit && query == nil { return false }
                        return handle(command)
                    }
                )
                .frame(maxHeight: .infinity)
                suggestions
            }
            .padding(20)
            .navigationTitle("Edit Draft")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { expanded = false } }
            }
        }
        .frame(minWidth: 560, minHeight: 540)
    }

    @ViewBuilder private var presetRow: some View {
        let presets = AgentPreset.selected(in: draft)
        if !presets.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(presets) { preset in
                        AgentPresetThumbnail(preset: preset)
                            .frame(width: 92, height: 92)
                            .overlay(alignment: .bottom) {
                                Text(preset.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(maxWidth: .infinity)
                                    .padding(4)
                                    .background(.black.opacity(0.68))
                            }
                            .clipShape(.rect(cornerRadius: 10))
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    let result = preset.removing(from: draft, selection: selection)
                                    replaceDraft(result.text, selection: result.selection)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 20, height: 20)
                                        .background(.black.opacity(0.72), in: .circle)
                                }
                                .buttonStyle(.plain)
                                .padding(4)
                                .accessibilityLabel("Remove \(preset.name)")
                                .accessibilityIdentifier("agent-preset-remove-\(preset.id)")
                            }
                            .help(preset.prompt)
                    }
                }
            }
        }
    }

    private func replaceDraft(_ text: String, selection range: NSRange) {
        dismissedQuery = nil
        draft = text
        selection = range
    }

    private func choose(_ item: AgentSuggestion) {
        guard let query else { return }
        let result = query.applying(item, to: draft)
        replaceDraft(result.text, selection: result.selection)
        if case .command(let command) = item { runCommand(command) }
    }

    private func handle(_ command: AgentPresetEditor.Command) -> Bool {
        if let query {
            let items = query.suggestions(targets: targets, filter: filter)
            if command == .escape {
                dismissedQuery = query
                return true
            }
            if !items.isEmpty {
                switch command {
                case .up: highlighted = max(0, highlighted - 1)
                case .down: highlighted = min(items.count - 1, highlighted + 1)
                case .tab, .submit: choose(items[min(highlighted, items.count - 1)])
                case .escape: break
                }
                return true
            }
        }
        guard command == .submit, !expanded else { return false }
        submit()
        return true
    }

    private func submit() {
        guard acceptsAttachments || agent.draftAttachments.isEmpty else {
            attachmentError = String(localized: "Choose an agent that supports attachments or remove the attachments.")
            return
        }
        AgentPreset.send(draft, to: agent)
        replaceDraft("", selection: NSRange(location: 0, length: 0))
        didSend()
    }
}
