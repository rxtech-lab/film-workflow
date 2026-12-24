import FilmCoreProtocol
import AVKit
import SwiftData
import SwiftUI
import VideoEditorCore
import VideoEditorUI

struct LibrarySkim: Equatable {
    let cell: FootageCell
    let time: TimeInterval
}

private struct LibrarySkimView: View {
    let state: EditorWindowState
    @State private var frame: CGImage?

    var body: some View {
        let skim = state.librarySkim
        ZStack {
            if skim != nil, let frame {
                Image(decorative: frame, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black)
            }
        }
        .allowsHitTesting(false)
        .task(id: skim) {
            guard let skim, let source = skim.cell.previewSource else {
                frame = nil
                return
            }
            let image = await source.thumbnail(at: skim.time, maximumSize: CGSize(width: 1920, height: 1080))
            guard !Task.isCancelled else { return }
            frame = image
        }
    }
}

/// Centre column: the editor for the selected footage, or the sequence player.
struct ViewerPanel: View {
    let index: LibraryIndex
    @Bindable var state: EditorWindowState
    let document: ProjectDocument
    let sequence: SequenceProject?

    var body: some View {
        activeViewer.overlay { LibrarySkimView(state: state) }
    }

    @ViewBuilder
    private var activeViewer: some View {
        if let session = state.blenderEditing.session {
            BlenderEditorViewer(session: session).id(session.asset.id)
        } else if let composition = state.composition {
            RemotionCompositionViewer(session: composition)
                .background(Color(nsColor: .underPageBackgroundColor))
        } else {
            mainBody
        }
    }

    private var mainBody: some View {
        VStack(spacing: 0) {
            if case .sequence = content {
                HStack {
                    if let sequence {
                        Text("\(sequence.width)×\(sequence.height) · \(sequence.fps)p")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Label(sequence.name, systemImage: "film").lineLimit(1)
                        if !sequence.activeLanguage.isEmpty {
                            Label(ProjectLanguageBadge.displayName(sequence.activeLanguage), systemImage: "globe")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                        }
                    } else {
                        Label("Viewer", systemImage: "play.rectangle")
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(.bar)
            }
            viewerContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    /// The item on screen: the footage being skimmed in the browser while
    /// the pointer is over it, otherwise the selection.
    private var shownItem: LibraryItemID? { state.footageSkim?.item ?? state.viewerSelection }

    /// What one footage viewer is playing, whoever chose it. Kept as a value
    /// so the Library and Marketplace tabs share the same viewer rather than
    /// each building one, which would unload the other's player on every swap.
    private struct ViewerFootage {
        let cell: FootageCell
        let name: String
        let versions: [FootageCell]
        let skimFraction: Double?
        let onSelectVersion: (UUID) -> Void
    }

    /// Which of the three things the centre column can be showing.
    private enum ViewerContent {
        case footage(ViewerFootage)
        case sceneDraft(ImportedAsset)
        /// An item picked in the library that has produced nothing yet.
        case nothingYet(LibraryItemID)
        case sequence
    }

    /// A pass over a library cell is the most immediate intent, so it wins;
    /// then an installed item held or skimmed on the Marketplace tab; then
    /// whatever is selected in this film.
    private var content: ViewerContent {
        if state.footageSkim == nil, let preview = state.marketplacePreview {
            return .footage(ViewerFootage(cell: preview.cell, name: preview.name, versions: [preview.cell],
                                          skimFraction: preview.skimFraction, onSelectVersion: { _ in }))
        }
        guard let item = shownItem, item.kind != .sequence else { return .sequence }
        if item.kind == .imported, let asset = index.imported(item.id), asset.is3DFilm, !asset.canDrag {
            return .sceneDraft(asset)
        }
        let cells = index.footage(for: item)
        let wanted = state.footageSkim?.cellID ?? state.currentVersion(for: item)
        guard let cell = cells.first(where: { $0.id == wanted }) ?? cells.first else { return .nothingYet(item) }
        return .footage(ViewerFootage(cell: cell, name: index.name(of: item) ?? cell.title, versions: cells,
                                      skimFraction: state.footageSkim?.fraction,
                                      onSelectVersion: { state.setCurrentVersion($0, for: item) }))
    }

    private var viewerContent: some View {
        Group {
            switch content {
            case .sceneDraft(let asset):
                BlenderScenePreview(asset: asset, workspace: document.blender)
            case .footage(let footage):
                FootageViewer(
                    cell: footage.cell,
                    name: footage.name,
                    versions: footage.versions,
                    onSelectVersion: footage.onSelectVersion,
                    skimFraction: footage.skimFraction,
                    player: state.footagePlayer, document: document
                )
            case .nothingYet(let item) where item.kind == .storyboard:
                StudioEmptyState(title: "No scenes yet", symbol: item.kind.systemImage,
                                 message: "Double-click the storyboard in the library to add scenes.")
            case .nothingYet(let item):
                StudioEmptyState(title: "Nothing to preview yet", symbol: item.kind.systemImage,
                                 message: "Generate footage from the inspector, then play it here.")
            case .sequence:
                if let sequence {
                    SequenceViewerView(controller: state.player, fps: sequence.fps, stage: MotionSequenceEngine.previews(sequence.timeline) ? AnyView(
                        MotionSequenceStage(timeline: sequence.timeline, document: document, controller: state.player, language: sequence.activeLanguage, sequenceID: sequence.id)
                            .id(sequence.id)
                    ) : nil)
                } else {
                    StudioEmptyState(title: "Ready for your story", symbol: "play.rectangle",
                                     message: "Select footage to preview, or create a sequence to start editing.")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Per-kind viewers

/// Caption project: the segment list, loaded after validation like the old
/// tab did, so a large transcript never blocks the selection change.
struct CaptionProjectViewer: View {
    let project: CaptionProject
    @State private var issues: [UUID: [CaptionValidationIssue]]?
    @State private var validatedAt: Date?

    var body: some View {
        Group {
            if let issues {
                CaptionSegmentListView(project: project, initialValidationIssues: issues, validatedProjectUpdate: validatedAt)
            } else {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large)
                    Text("Loading Captions…").font(.headline)
                    Text(project.name).font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: project.projectUUID) {
            await Task.yield()
            project.ensureVersioned()
            let snapshot = project.snapshot()
            let found = await Task.detached(priority: .userInitiated) {
                CaptionTranscriptValidator.rowIssuesBySegmentID(in: snapshot)
            }.value
            guard !Task.isCancelled else { return }
            validatedAt = project.updatedAt
            issues = found
        }
    }
}
