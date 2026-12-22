import Foundation
import SwiftData
import VideoEditorCore

/// A film's edit: the timeline the bottom panel shows and the renderer exports.
///
/// The timeline itself is a Codable value from the video editor package,
/// stored as JSON so the package stays free of SwiftData.
@Model
final class SequenceProject: GroupableProject {
    var id: UUID = UUID()
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var groupID: UUID?

    var width: Int = 1920
    var height: Int = 1080
    var fps: Int = 30
    var storyboardID: UUID?
    var storyboardRevision: UUID?
    var timelineData: Data = Data()
    var timelinePixelsPerSecond: Double = 40

    /// BCP-47 code of the sequence's original language, if tagged. Empty when unspecified.
    var sourceLanguage: String = ""
    /// Active language for live preview, audio playback, and export. Empty means original.
    var activeLanguage: String = ""
    /// Languages explicitly added to or translated for this sequence.
    var languages: [String] = []

    @Transient private var cachedTimeline: Timeline?
    @Transient private var cachedTimelineData: Data?
    @Transient private var undoEntries = NSHashTable<TimelineUndoEntry>.weakObjects()

    init(name: String) {
        self.name = name
        self.createdAt = Date()
        self.updatedAt = Date()
        self.groupID = nil
        var timeline = Timeline(width: 1920, height: 1080, fps: 30)
        timeline.id = id
        self.timelineData = (try? TimelineCodec.encode(timeline)) ?? Data()
        self.cachedTimeline = timeline
        self.cachedTimelineData = self.timelineData
    }

    var timeline: Timeline {
        get {
            // Register the stored data dependency even on a cache hit so inspector
            // controls and thumbnails refresh after an atomic timeline edit.
            let data = timelineData
            // A save from another context refreshes timelineData directly.
            // The decoded cache is valid only for those exact stored bytes.
            if let cachedTimeline, cachedTimelineData == data { return cachedTimeline }
            let decoded = Self.repairingRemotionKinds((try? TimelineCodec.decode(data)) ?? Timeline(width: width, height: height, fps: fps))
            cachedTimeline = decoded
            cachedTimelineData = data
            return decoded
        }
        set {
            cachedTimeline = newValue
            width = newValue.width
            height = newValue.height
            fps = newValue.fps
            if let data = try? TimelineCodec.encode(newValue), data != timelineData {
                timelineData = data
                updatedAt = Date()
            }
            cachedTimelineData = timelineData
        }
    }

    /// The source id is authoritative. A `remotion:` clip stored with another
    /// kind (an agent-written timeline did this) skips the live preview and
    /// sits on a "Not rendered yet" slate even when a render exists.
    private static func repairingRemotionKinds(_ timeline: Timeline) -> Timeline {
        var timeline = timeline
        for t in timeline.tracks.indices {
            for c in timeline.tracks[t].clips.indices {
                let source = timeline.tracks[t].clips[c].source
                guard source.kind != .remotion, DocumentMediaResolver.parse(source.id)?.0 == .remotion else { continue }
                timeline.tracks[t].clips[c].source = ClipSource(id: source.id, kind: .remotion, displayName: source.displayName)
            }
        }
        return timeline
    }

    /// Uses the window's native undo stack so Edit > Undo/Redo and their
    /// keyboard shortcuts share history with the editor's text fields.
    func editTimeline(_ newValue: Timeline, basedOn base: Timeline? = nil, undoManager: UndoManager?,
                      actionName: String = String(localized: "Edit Timeline")) {
        // A peer may have changed the live projection since mouse-down. Send
        // the original base to the session so it can merge or retain a draft.
        let previous = base ?? timeline
        guard previous != newValue, timeline != newValue else { return }
        timeline = newValue
        #if !FILM_CORE
        if let session = ProjectStorage.for(model: self).session {
            // UndoManager collects the inverse synchronously during undo/redo.
            // A new user edit enters native history only after the core accepts it.
            let reversing = undoManager?.isUndoing == true || undoManager?.isRedoing == true
            if reversing { registerHistory(previous, undoManager, actionName) }
            session.submitTimeline(sequenceID: id, previous: previous, next: newValue) { [weak self, weak undoManager] canonicalPrevious in
                if !reversing { self?.registerHistory(canonicalPrevious, undoManager, actionName) }
            }
            return
        }
        #endif
        registerHistory(previous, undoManager, actionName)
    }

    private func registerHistory(_ previous: Timeline, _ undoManager: UndoManager?, _ actionName: String) {
        guard let undoManager else { return }
        let ownGroup = undoManager.groupingLevel == 0 && !undoManager.groupsByEvent
        if ownGroup { undoManager.beginUndoGrouping() }
        defer { if ownGroup { undoManager.endUndoGrouping() } }
        let entry = TimelineUndoEntry(previous, manager: undoManager)
        undoEntries.add(entry)
        undoManager.registerUndo(withTarget: entry) { [weak self, entry] _ in
            self?.editTimeline(entry.timeline, undoManager: entry.manager, actionName: actionName)
        }
        undoManager.setActionName(actionName)
    }

    func refreshTimelineUndo(_ update: (Timeline) -> Timeline?) {
        for entry in undoEntries.allObjects {
            if let timeline = update(entry.timeline) {
                entry.timeline = timeline
            } else {
                entry.manager?.removeAllActions(withTarget: entry)
            }
        }
    }

    func discardTimelineUndo() {
        refreshTimelineUndo { _ in nil }
    }

    // MARK: - Multi-language support

    /// Unique Remotion projects referenced by clips on this sequence.
    @MainActor
    func referencedRemotionProjects(in context: ModelContext) -> [RemotionProject] {
        var ids: [UUID] = []
        for clip in timeline.allClips where clip.source.kind == .remotion {
            if let (prefix, uuid) = DocumentMediaResolver.parse(clip.source.id),
               prefix == .remotion, !ids.contains(uuid) {
                ids.append(uuid)
            }
        }
        return ids.compactMap { id in
            try? context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first
        }
    }

    /// Unique 3D films referenced by clips on this sequence.
    @MainActor
    func referencedBlenderAssets(in context: ModelContext) -> [ImportedAsset] {
        var ids: [UUID] = []
        for clip in timeline.allClips {
            if let (prefix, uuid) = DocumentMediaResolver.parse(clip.source.id),
               prefix == .imported, !ids.contains(uuid) {
                ids.append(uuid)
            }
        }
        return ids.compactMap { id in
            try? context.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first
        }.filter(\.isBlender)
    }

    /// Unique Narrative projects referenced by narration clips on this sequence.
    @MainActor
    func referencedNarrativeProjects(in context: ModelContext) -> [NarrativeProject] {
        var projectIDs: [UUID] = []
        var result: [NarrativeProject] = []
        for clip in timeline.allClips {
            guard let (prefix, uuid) = DocumentMediaResolver.parse(clip.source.id),
                  prefix == .narration else { continue }
            guard let take = try? context.fetch(FetchDescriptor<GeneratedNarrative>(predicate: #Predicate { $0.id == uuid })).first,
                  let project = take.project, !projectIDs.contains(project.id) else { continue }
            projectIDs.append(project.id)
            result.append(project)
        }
        return result
    }

    /// Unique Caption projects referenced by caption clips on this sequence.
    @MainActor
    func referencedCaptionProjects(in context: ModelContext) -> [CaptionProject] {
        var ids: [UUID] = []
        for clip in timeline.allClips where clip.source.kind == .captions {
            if let (prefix, uuid) = DocumentMediaResolver.parse(clip.source.id),
               prefix == .caption, !ids.contains(uuid) {
                ids.append(uuid)
            }
        }
        return ids.compactMap { id in
            try? context.fetch(FetchDescriptor<CaptionProject>(predicate: #Predicate { $0.projectUUID == id })).first
        }
    }

    /// Every non-empty translated language available on this sequence: explicitly registered
    /// sequence languages plus languages already translated on its Remotion, Narrative, or Caption clips.
    @MainActor
    func availableLanguages(in context: ModelContext) -> [String] {
        var codes = Set(languages.filter { !$0.isEmpty })
        for project in referencedRemotionProjects(in: context) {
            codes.formUnion(project.supportedLanguages)
        }
        for project in referencedNarrativeProjects(in: context) {
            codes.formUnion(project.supportedLanguages)
        }
        for project in referencedCaptionProjects(in: context) {
            codes.formUnion(project.translatedLanguages)
        }
        for asset in referencedBlenderAssets(in: context) {
            codes.formUnion(asset.blenderLink?.languages ?? [])
        }
        if !activeLanguage.isEmpty { codes.insert(activeLanguage) }
        return codes.sorted()
    }

    func addLanguage(_ code: String) {
        guard !code.isEmpty else { return }
        if !languages.contains(code) {
            languages.append(code)
            languages.sort()
            updatedAt = Date()
        }
    }

    func removeLanguage(_ code: String) {
        guard !code.isEmpty else { return }
        languages.removeAll { $0 == code }
        if activeLanguage == code { activeLanguage = "" }
        updatedAt = Date()
    }

    func setActiveLanguage(_ code: String) {
        if !code.isEmpty, !languages.contains(code) {
            languages.append(code)
            languages.sort()
        }
        guard activeLanguage != code else { return }
        activeLanguage = code
        updatedAt = Date()
    }
}

private final class TimelineUndoEntry {
    var timeline: Timeline
    weak var manager: UndoManager?

    init(_ timeline: Timeline, manager: UndoManager) {
        self.timeline = timeline
        self.manager = manager
    }
}
