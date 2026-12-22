import SwiftData
import SwiftUI
import VideoEditorCore

// Which tabs the inspector shows for each footage model, following
// `TimelineDraggable+Models.swift`: a model gains a tab by conforming to the
// protocol that describes it, and the panel never switches on kind.

extension MusicProject: InspectorProtocol, EditorTabProviding {
    var libraryItemID: LibraryItemID { LibraryItemID(kind: .music, id: id) }
    var footageName: String { name }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView { AnyView(MusicProjectParametersView(project: self)) }
    func makeInspectorFooter(_ context: InspectorContext) -> AnyView? { AnyView(MusicInspectorFooter(project: self)) }
    var editorTabID: String { "composition" }
    var editorTabTitle: LocalizedStringKey { "Composition" }
    var editorTabSystemImage: String { "music.note.list" }
    func makeEditorTab(_ context: InspectorContext) -> AnyView { AnyView(MusicProjectEditorView(project: self)) }
}

extension NarrativeProject: InspectorProtocol, EditorTabProviding, TranslationTabProviding {
    var libraryItemID: LibraryItemID { LibraryItemID(kind: .narration, id: id) }
    var footageName: String { name }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView { AnyView(NarrativeProjectParametersView(project: self)) }
    func makeInspectorFooter(_ context: InspectorContext) -> AnyView? { AnyView(NarrationInspectorFooter(project: self)) }
    var editorTabID: String { "transcript" }
    var editorTabTitle: LocalizedStringKey { "Transcript" }
    var editorTabSystemImage: String { "text.quote" }
    func makeEditorTab(_ context: InspectorContext) -> AnyView { AnyView(TranscriptEditorView(project: self)) }
    func makeTranslationTab(_ context: InspectorContext) -> AnyView {
        AnyView(NarrativeTranslationTab(project: self, context: context))
    }
}

extension CaptionProject: InspectorProtocol, EditorTabProviding, CaptionStyleProviding, TranslationTabProviding {
    var libraryItemID: LibraryItemID { LibraryItemID(kind: .caption, id: projectUUID) }
    var footageName: String { name }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView {
        AnyView(CaptionProjectParametersView(project: self, isTranscribing: context.state.busyItems.contains(libraryItemID)))
    }
    func makeInspectorFooter(_ context: InspectorContext) -> AnyView? { AnyView(CaptionInspectorFooter(project: self, state: context.state)) }
    var editorTabID: String { "captions" }
    var editorTabTitle: LocalizedStringKey { "Captions" }
    var editorTabSystemImage: String { "captions.bubble" }
    func makeEditorTab(_ context: InspectorContext) -> AnyView { AnyView(CaptionProjectViewer(project: self).id(projectUUID)) }
    func makeStyleTab(_ context: InspectorContext) -> AnyView { AnyView(CaptionStyleTab(project: self, context: context)) }
    func makeTranslationTab(_ context: InspectorContext) -> AnyView {
        AnyView(CaptionTranslationTab(project: self) {
            context.state.openTranslationSheet(for: .caption(self.projectUUID))
        })
    }
}

extension ImageGenProject: InspectorProtocol {
    var libraryItemID: LibraryItemID { LibraryItemID(kind: .image, id: id) }
    var footageName: String { name }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView { AnyView(ImageGenProjectParametersView(project: self)) }
    func makeInspectorFooter(_ context: InspectorContext) -> AnyView? { AnyView(ImageInspectorFooter(project: self)) }
}

extension VideoGenProject: InspectorProtocol {
    var libraryItemID: LibraryItemID { LibraryItemID(kind: .video, id: id) }
    var footageName: String { name }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView { AnyView(VideoGenProjectParametersView(project: self)) }
    func makeInspectorFooter(_ context: InspectorContext) -> AnyView? { AnyView(VideoInspectorFooter(project: self)) }
}

extension RemotionProject: InspectorProtocol, EditorTabProviding, TranslationTabProviding {
    var libraryItemID: LibraryItemID { LibraryItemID(kind: .remotion, id: id) }
    var footageName: String { name }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView { AnyView(RemotionSettingsTab(project: self)) }
    func makeInspectorFooter(_ context: InspectorContext) -> AnyView? {
        AnyView(RemotionInspectorFooter(project: self) { context.state.openComposition(self) })
    }
    var editorTabID: String { "elements" }
    var editorTabTitle: LocalizedStringKey { "Elements" }
    var editorTabSystemImage: String { "square.on.square.dashed" }
    func makeEditorTab(_ context: InspectorContext) -> AnyView {
        AnyView(RemotionElementsTab(project: self) { context.state.openComposition(self) }.id(id).accessibilityIdentifier("remotion.elements"))
    }
    func makeTranslationTab(_ context: InspectorContext) -> AnyView {
        AnyView(RemotionTranslationTab(project: self, context: context))
    }
}

extension ImportedAsset: InspectorProtocol {
    var libraryItemID: LibraryItemID { LibraryItemID(kind: .imported, id: id) }
    var footageName: String { name }
    var settingsTabTitle: LocalizedStringKey { is3DFilm ? "3D" : "File" }
    var settingsTabSystemImage: String { is3DFilm ? "cube" : "doc" }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView {
        if is3DFilm { return AnyView(BlenderInspector(asset: self, context: context).id(id)) }
        return AnyView(ImportedInspector(asset: self))
    }
}

extension SequenceProject: InspectorProtocol, TranslationTabProviding {
    var libraryItemID: LibraryItemID { LibraryItemID(kind: .sequence, id: id) }
    var footageName: String { name }
    var settingsTabID: String { InspectorTabResolver.sequenceTabID }
    var settingsTabTitle: LocalizedStringKey { "Sequence" }
    var settingsTabSystemImage: String { "film.stack" }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView {
        AnyView(SequenceInspector(sequence: self, document: context.document, onRender: context.onRender) {
            context.state.openTranslationSheet(for: .sequence(self.id))
        })
    }
    func makeTranslationTab(_ context: InspectorContext) -> AnyView {
        AnyView(SequenceTranslationTab(sequence: self, context: context))
    }
}


extension ScreenRecordingProject: InspectorProtocol {
    var libraryItemID: LibraryItemID { .init(kind: .screenRecording, id: id) }
    var footageName: String { name }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView { AnyView(ScreenRecordingInspector(project: self, context: context)) }
    func makeInspectorFooter(_ context: InspectorContext) -> AnyView? { AnyView(RecordingInspectorFooter(project: self, context: context)) }
}

extension AudioRecordingProject: InspectorProtocol {
    var libraryItemID: LibraryItemID { .init(kind: .audioRecording, id: id) }
    var footageName: String { name }
    func makeSettingsTab(_ context: InspectorContext) -> AnyView { AnyView(AudioRecordingInspector(project: self, context: context)) }
    func makeInspectorFooter(_ context: InspectorContext) -> AnyView? { AnyView(AudioRecordingInspectorFooter(project: self, context: context)) }
}
