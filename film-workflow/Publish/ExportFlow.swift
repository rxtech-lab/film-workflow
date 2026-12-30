import SwiftData
import SwiftUI
import VideoEditorCore

/// What the toolbar's Export menu, or the inspector's Render button, asked for.
struct ExportRequest: Identifiable, Hashable {
    enum Goal: Hashable { case disk, social }
    let id = UUID()
    let goal: Goal
    /// Preselected, and first in the grid.
    var sequenceID: UUID?
    /// The inspector already names its sequence, so it starts one step later.
    var skipsSequencePicker = false
}

/// The questions both exports ask first: which sequence, and which language.
@MainActor
struct ExportChoices {
    struct Item: Identifiable {
        let sequence: SequenceProject
        let duration: TimeInterval
        var id: UUID { sequence.id }
    }

    struct Version: Identifiable, Hashable {
        /// Empty for the original.
        let code: String
        let name: String
        var id: String { code }
    }

    /// Sequences that have something to render: the preferred one first, then
    /// the most recently edited.
    static func sequences(_ all: [SequenceProject], preferred: UUID?) -> [Item] {
        all.map { Item(sequence: $0, duration: $0.timeline.duration) }
            .filter { $0.duration > 0 && $0.duration.isFinite }
            .sorted {
                if ($0.id == preferred) != ($1.id == preferred) { return $0.id == preferred }
                return $0.sequence.updatedAt > $1.sequence.updatedAt
            }
    }

    static func versions(of sequence: SequenceProject, translated: [String]) -> [Version] {
        ([""] + translated.filter { !$0.isEmpty && $0 != sequence.sourceLanguage }).map {
            Version(code: $0, name: ProjectLanguageBadge.displayName($0, sourceLanguage: sequence.sourceLanguage))
        }
    }

    /// The version the editor is showing, when it is one of the choices.
    static func defaultLanguage(for sequence: SequenceProject, among versions: [Version]) -> String {
        versions.contains { $0.code == sequence.activeLanguage } ? sequence.activeLanguage : ""
    }
}

/// One sheet from "which sequence?" to a finished export or a published video.
/// Each question is a page of its own; Back returns to the one before.
struct ExportFlowSheet: View {
    typealias Render = (SequenceProject, String, TimelineExporter.Options, CaptionRenderRequest, SequenceRenderDestination, BlenderExportSnapshot) -> Void

    enum Page: Hashable { case sequence, language, settings, channel, details, thumbnail, review, publishing }

    let request: ExportRequest
    let document: ProjectDocument
    let index: LibraryIndex
    let onRender: Render
    let onClose: () -> Void

    @Environment(\.modelContext) private var modelContext
    @State private var path: [Page]
    @State private var sequenceID: UUID?
    @State private var language: String?
    @State private var channels = ChannelPicker.Model()
    @State private var draft: PublishDraft?
    @State private var job: PublishJob?
    @State private var isFindingChannels = false

    init(request: ExportRequest, document: ProjectDocument, index: LibraryIndex, onRender: @escaping Render, onClose: @escaping () -> Void) {
        self.request = request
        self.document = document
        self.index = index
        self.onRender = onRender
        self.onClose = onClose
        let items = ExportChoices.sequences(index.sequences, preferred: request.sequenceID)
        _sequenceID = State(initialValue: items.first?.id)
        _path = State(initialValue: [.sequence])
    }

    private var items: [ExportChoices.Item] { ExportChoices.sequences(index.sequences, preferred: request.sequenceID) }
    private var sequence: SequenceProject? { items.first { $0.id == sequenceID }?.sequence }
    private var versions: [ExportChoices.Version] {
        sequence.map { ExportChoices.versions(of: $0, translated: $0.availableLanguages(in: modelContext)) } ?? []
    }
    private var chosenLanguage: String {
        sequence.map { language ?? ExportChoices.defaultLanguage(for: $0, among: versions) } ?? ""
    }
    private var page: Page { path.last ?? .sequence }

    var body: some View {
        VStack(spacing: 0) {
            if page != .settings {
                header
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if page != .settings, page != .publishing {
                Divider()
                footer
            }
        }
        .frame(width: page == .settings ? 500 : 900, height: page == .settings ? nil : 640)
        .onAppear {
            if request.skipsSequencePicker, path == [.sequence], sequence != nil { afterSequence(replacing: true) }
        }
        .onChange(of: sequenceID) { language = nil; draft = nil }
        .onChange(of: language) { draft = nil }
        .statusOverlay(isFindingChannels ? String(localized: "Looking up your channels…") : nil)
        .interactiveDismissDisabled(draft?.isBusy == true)
    }

    // MARK: - Pages

    @ViewBuilder
    private var content: some View {
        switch page {
        case .sequence:
            if items.isEmpty {
                StudioEmptyState(title: "Nothing to export yet", symbol: "film.stack",
                                 message: "Add clips to a sequence, then export it here.")
            } else {
                PreviewGrid {
                    ForEach(items) { item in
                        let built = SequenceLibraryPreview.build(for: item.sequence, index: index)
                        SequencePreviewCard(title: item.sequence.name,
                                            detail: "\(item.sequence.width) × \(item.sequence.height) · \(item.sequence.fps) fps",
                                            source: built?.source, duration: item.duration, isSelected: item.id == sequenceID,
                                            select: { sequenceID = item.id }, confirm: advance)
                    }
                }
            }
        case .language:
            PreviewGrid {
                ForEach(versions) { version in
                    if let sequence {
                        let built = SequenceLibraryPreview.build(for: sequence, language: version.code, index: index)
                        SequencePreviewCard(title: version.name, source: built?.source, duration: built?.duration ?? sequence.timeline.duration,
                                            isSelected: version.code == chosenLanguage,
                                            select: { language = version.code }, confirm: advance)
                    }
                }
            }
        case .settings:
            if let sequence {
                SequenceRenderSheet(sequence: sequence, language: chosenLanguage, onRender: { options, captions, destination, snapshot in
                    onRender(sequence, chosenLanguage, options, captions, destination, snapshot)
                }, onCancel: onClose, onBack: path.count > 1 ? { path.removeLast() } : nil)
            }
        case .channel:
            ChannelPicker(model: channels)
        case .details:
            if let draft {
                PublishDetailsView(draft: draft, editThumbnail: { path.append(.thumbnail) }, changeChannel: {
                    path.removeAll { $0 == .details }
                    if path.last != .channel { path.append(.channel) }
                })
            }
        case .thumbnail:
            if let draft { ThumbnailEditorView(draft: draft) }
        case .review:
            if let draft { PublishReviewView(draft: draft, improve: improve) }
        case .publishing:
            if let job { PublishJobView(job: job, close: onClose) }
        }
    }

    private var title: LocalizedStringKey {
        switch page {
        case .sequence: request.goal == .social ? "Choose a Sequence to Publish" : "Choose a Sequence to Export"
        case .language: "Choose a Language Version"
        case .settings: "Render Sequence"
        case .channel: "Choose a Channel"
        case .details: "Video Details"
        case .thumbnail: "Thumbnail"
        case .review: "Review Before Publishing"
        case .publishing: job?.isFinished == true ? "Published" : "Publishing"
        }
    }

    private var subtitle: String? {
        guard page != .sequence, let sequence else { return nil }
        guard versions.count > 1, page != .language else { return sequence.name }
        return "\(sequence.name) · \(versions.first { $0.code == chosenLanguage }?.name ?? "")"
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: request.goal == .social ? "paperplane" : "square.and.arrow.down").font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .frame(height: 60)
    }

    private var footer: some View {
        HStack {
            if path.count > 1 {
                Button("Back", systemImage: "chevron.left") { path.removeLast() }.disabled(draft?.isBusy == true)
            }
            Spacer()
            Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
            if page == .thumbnail {
                Button("Done") { path.removeLast() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            } else {
                Button(action: advance) { Text(continueLabel) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canContinue)
                    .accessibilityIdentifier("export.continue")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }

    private var continueLabel: LocalizedStringKey { page == .review ? "Publish" : "Continue" }

    private var canContinue: Bool {
        switch page {
        case .sequence, .language: sequence != nil
        case .channel: channels.selected != nil && !channels.isConnecting
        case .details: draft?.canReview == true
        case .review: draft?.isPublishable == true
        default: false
        }
    }

    // MARK: - Moving on

    private func advance() {
        guard canContinue else { return }
        switch page {
        case .sequence: afterSequence()
        case .language: afterLanguage()
        case .channel: openDetails()
        case .details:
            guard draft?.validate() == true else { return }
            path.append(.review)
        case .review: publish()
        default: break
        }
    }

    private func afterSequence(replacing: Bool = false) {
        if replacing { path = [] }
        // Asking which of one language to use would only be in the way.
        if versions.count > 1 { path.append(.language) } else { afterLanguage() }
    }

    private func afterLanguage() {
        guard request.goal == .social else { path.append(.settings); return }
        guard !isFindingChannels else { return }
        isFindingChannels = true
        Task {
            await channels.load()
            isFindingChannels = false
            // One connected channel is not a choice. It can be changed from the next page.
            if channels.usable.count == 1 { channels.selectedID = channels.usable[0].id; openDetails() } else { path.append(.channel) }
        }
    }

    private func openDetails() {
        guard let account = channels.selected, let sequence else { return }
        if draft?.account.id != account.id || draft?.sequence.id != sequence.id || draft?.language != chosenLanguage {
            let built = SequenceLibraryPreview.build(for: sequence, language: chosenLanguage, index: index)
            let previous = draft
            draft = PublishDraft(document: document, sequence: sequence, language: chosenLanguage, account: account,
                                 source: built?.source, context: modelContext)
            // Another channel on the same platform takes the same answers.
            if let previous, previous.sequence.id == sequence.id, previous.account.platform == account.platform { draft?.adopt(previous) }
        }
        path.append(.details)
    }

    private func publish() {
        guard let draft else { return }
        draft.prepareToPublish { snapshot in
            job = PublishCoordinator.shared.start(draft, snapshot: snapshot)
            path = [.publishing]
        }
    }

    private func improve(_ instruction: String) {
        MarketplaceAgentLauncher.start(title: String(localized: "Improve \(sequence?.name ?? "")"), instruction: instruction, document: document)
        onClose()
    }
}
