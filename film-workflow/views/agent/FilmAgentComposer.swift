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
    @State private var historyIndex = -1
    @State private var importing = false
    @State private var attachmentError: String?

    private var acceptsAttachments: Bool { agent.activeClient.capabilities.contains(.attachments) }
    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !agent.draftAttachments.isEmpty
    }

    private var query: AgentComposerQuery? {
        let current = AgentComposerQuery(draft: draft, selection: selection)
        return current == dismissedQuery ? nil : current
    }

    var body: some View {
        let items = query?.suggestions(targets: targets, filter: filter) ?? []
        let showPicker = !items.isEmpty || (query?.trigger == "@" && filter != .all)
        VStack(spacing: 8) {
            if showPicker {
                AgentSuggestionPicker(
                    items: items, showCategories: query?.trigger == "@", hasFootage: !targets.isEmpty,
                    filter: $filter, highlighted: $highlighted, choose: choose
                )
                .padding(.horizontal, 8)
            }
            VStack(spacing: 8) {
                AgentQueuedTurns(agent: agent)
                field(showPicker: showPicker)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 12)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 + 8 }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .onAppear { selection = NSRange(location: draft.utf16.count, length: 0) }
        .onChange(of: query) { previous, current in
            highlighted = 0
            if previous?.range.location != current?.range.location { filter = .all }
        }
        .onChange(of: filter) { highlighted = 0 }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
            do { addFiles(try result.get()) }
            catch { attachmentError = error.localizedDescription }
        }
        .alert("Attachment Error", isPresented: Binding(
            get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } }
        )) {
            Button("OK") { attachmentError = nil }
        } message: {
            Text(attachmentError ?? "")
        }
    }

    private func field(showPicker: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            presetRow
            AgentFileAttachmentRow(agent: agent)
            AgentPresetEditor(
                text: Binding(get: { draft }, set: {
                    historyIndex = -1
                    dismissedQuery = nil
                    draft = $0
                }),
                selection: $selection, height: $editorHeight, completionsVisible: showPicker,
                acceptsAttachments: acceptsAttachments,
                onAddAttachments: { agent.draftAttachments.append(contentsOf: $0) },
                onError: { attachmentError = $0 },
                onCommand: handle
            )
            .frame(height: editorHeight)
            HStack(spacing: 10) {
                if acceptsAttachments {
                    Button("Add files or folders", systemImage: "plus") { importing = true }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .help("Add files or folders")
                        .accessibilityIdentifier("agent-composer-add-attachment")
                }
                Spacer(minLength: 0)
                accessories()
                if agent.phase.isBusy {
                    Button("Stop", systemImage: "stop.fill") { agent.stop() }
                        .tint(.red)
                        .accessibilityIdentifier("agent-composer-stop")
                } else {
                    Button("Send", systemImage: "arrow.up", action: submit)
                        .disabled(!canSend)
                        .accessibilityIdentifier("agent-composer-send")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .dropDestination(for: URL.self) { urls, _ in
            guard acceptsAttachments, urls.allSatisfy(\.isFileURL) else { return false }
            addFiles(urls)
            return true
        }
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

    private func addFiles(_ urls: [URL]) {
        for url in urls {
            do { agent.draftAttachments.append(try AgentComposerAttachment.load(url)) }
            catch { attachmentError = error.localizedDescription }
        }
    }

    private func replaceDraft(_ text: String, selection range: NSRange, history: Int = -1) {
        historyIndex = history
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
        switch command {
        case .submit: submit(); return true
        case .up, .down: return recall(offset: command == .up ? 1 : -1)
        case .tab, .escape: return false
        }
    }

    private func recall(offset: Int) -> Bool {
        guard historyIndex >= 0 || (draft.isEmpty && offset > 0) else { return false }
        let history = agent.thread.messages.reversed().filter { $0.role == .user && !$0.plainText.isEmpty }
        let next = historyIndex + offset
        guard next < history.count else { return true }
        let text = next < 0 ? "" : AgentPreset.draftText(history[next].plainText)
        replaceDraft(text, selection: NSRange(location: text.utf16.count, length: 0), history: next)
        return true
    }

    private func submit() {
        guard canSend else { return }
        guard acceptsAttachments || agent.draftAttachments.isEmpty else {
            attachmentError = String(localized: "Choose an agent that supports attachments or remove the attachments.")
            return
        }
        AgentPreset.send(draft, to: agent)
        replaceDraft("", selection: NSRange(location: 0, length: 0))
        didSend()
    }
}
