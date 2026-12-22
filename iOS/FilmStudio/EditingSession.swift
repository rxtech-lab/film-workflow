import UniformTypeIdentifiers
import AVFoundation
import SwiftData
import SwiftUI
import VideoEditorCore

extension ImportedAsset {
    // A Mac scene has a duration and poster even before a movie exists.
    var needsMacRender: Bool {
        guard let draft = realityDraft else { return false }
        return !draft.rendered || resolveURL() == nil
    }
}

struct Footage: Identifiable {
    var source: ClipSource
    var duration: Double
    var poster: URL?
    private(set) var importedAsset: ImportedAsset?
    var id: String { source.id }

    init(_ prefix: DocumentMediaResolver.SourceKindPrefix, _ id: UUID, _ kind: SourceKind,
         _ name: String, _ duration: Double, _ poster: URL? = nil) {
        source = ClipSource(id: DocumentMediaResolver.sourceID(prefix, id), kind: kind, displayName: name)
        self.duration = kind == .image ? FootageDragItem.defaultStillDuration : duration
        self.poster = poster
    }

    init(_ asset: ImportedAsset) {
        self.init(.imported, asset.id, SourceKind(rawValue: asset.kind) ?? .video, asset.name,
                  asset.durationSeconds, asset.kindEnum == .image ? asset.resolveURL() : asset.thumbnailURL)
        importedAsset = asset
    }
}

@Observable
final class EditingSession {
    let film: ProjectDocument
    let sequence: SequenceProject
    let player = TimelinePlayerController()
    var selection: UUID?
    var error: String?
    private(set) var undo: [Timeline] = []
    private(set) var redo: [Timeline] = []
    var timeline: Timeline { sequence.timeline }
    var selected: Clip? { selection.flatMap { timeline.clip(id: $0) } }
    var resolver: DocumentMediaResolver {
        DocumentMediaResolver(document: film, width: sequence.width, height: sequence.height,
                              fps: sequence.fps, language: sequence.activeLanguage)
    }

    func reviewExport() throws -> BlenderExportSnapshot {
        try BlenderExportSnapshot(timeline: timeline, context: film.context, language: sequence.activeLanguage)
    }

    func exportResolver(for review: BlenderExportSnapshot) throws -> DocumentMediaResolver {
        try review.validate(for: timeline, in: film.storage)
        var result = resolver
        result.blenderMovies = review.media
        return result
    }

    init(film: ProjectDocument, sequence: SequenceProject) {
        self.film = film
        self.sequence = sequence
    }

    func reload() {
        if timeline.isEmpty { player.unload() }
        else { player.load(timeline, resolver: resolver) }
    }

    func edit(_ change: (inout Timeline) throws -> Void) throws {
        let previous = timeline
        var next = previous
        do {
            try change(&next)
            guard next != previous else { return }
            try commit(next)
            undo.append(previous)
            if undo.count > 50 { undo.removeFirst() }
            redo.removeAll()
        } catch {
            film.context.rollback()
            if error as? TimelineEditError == .overlap { throw FilmError("This change would overlap another clip.") }
            throw error
        }
    }

    private func commit(_ value: Timeline) throws {
        _ = try TimelineCodec.encode(value)
        sequence.timeline = value
        do { try film.context.save() }
        catch { film.context.rollback(); throw error }
        player.pause()
        player.seek(to: min(player.currentTime, value.duration))
        if selected == nil { selection = nil }
        reload()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func history(back: Bool) {
        guard let target = back ? undo.last : redo.last else { return }
        let current = timeline
        do {
            try commit(target)
            if back { undo.removeLast(); redo.append(current) }
            else { redo.removeLast(); undo.append(current) }
        } catch { self.error = error.localizedDescription }
    }

    func append(_ item: Footage) throws {
        if case let (.imported, id)? = DocumentMediaResolver.parse(item.id) {
            let descriptor = FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })
            guard let asset = try film.context.fetch(descriptor).first else { throw FilmError("This media is unavailable.") }
            guard !asset.needsMacRender else { throw FilmError("Render this 3D film on your Mac before adding it.") }
        }
        guard item.duration.isFinite, item.duration > 0 else { throw FilmError("The source has no playable duration.") }
        let kind: TrackKind = switch item.source.kind {
        case .audio: .audio
        case .captions: .caption
        default: .video
        }
        let clip = Clip(source: item.source, start: 0, duration: item.duration,
                        sourceDuration: item.source.kind.isTimeless ? nil : item.duration)
        try edit { value in
            let trackID = value.tracks.first { $0.kind == kind && $0.isEnabled }?.id
                ?? TimelineEditor.addTrack(&value, kind: kind)
            try TimelineEditor.append(&value, clip: clip, on: trackID)
        }
        select(clip.id)
    }

    func addCaption(_ text: String, seconds: Double) throws {
        let project = CaptionProject(name: String(text.prefix(48)))
        project.segments = [CaptionSegment(startMs: 0, endMs: Int(seconds * 1000), text: text)]
        film.context.insert(project)
        let source = ClipSource(id: DocumentMediaResolver.sourceID(.caption, project.projectUUID),
                                kind: .captions, displayName: project.name)
        let clip = Clip(source: source, start: player.currentTime, duration: seconds, sourceDuration: seconds, text: .caption)
        try edit { value in
            let id = value.tracks.first { $0.kind == .caption && $0.isEnabled && !$0.clips.contains { $0.range.overlaps(clip.range) } }?.id
                ?? TimelineEditor.addTrack(&value, kind: .caption)
            try TimelineEditor.insert(&value, clip: clip, on: id)
        }
        select(clip.id)
    }

    func select(_ id: UUID) {
        selection = id
        player.pause()
        if let selected { player.seek(to: selected.start) }
    }

    func split() {
        guard let selected else { return }
        do {
            var right: UUID?
            try edit { right = try TimelineEditor.split(&$0, clipID: selected.id, at: player.currentTime) }
            if let right { selection = right }
        } catch { self.error = error.localizedDescription }
    }

    func importFile(_ url: URL) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let type = UTType(filenameExtension: url.pathExtension),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw FilmError("Select a video, photo or audio file.")
        }
        let kind: ImportedAssetKind
        if type.conforms(to: .movie) { kind = .video }
        else if type.conforms(to: .image) { kind = .image }
        else if type.conforms(to: .audio) { kind = .audio }
        else { throw FilmError("Unsupported media type.") }
        let storage = film.storage
        let path = try await Task.detached {
            try storage.copyFile(from: url, kind: .imported, fallbackExtension: url.pathExtension)
        }.value
        let asset = ImportedAsset(name: url.filmName, kind: kind, originalPath: url.lastPathComponent)
        asset.relativePath = path
        await MediaImporter.probe(asset, mediaURL: storage.absoluteURL(for: path), kind: kind, storage: storage)
        do {
            guard kind == .image ? asset.width > 0 : asset.durationSeconds > 0 else {
                throw FilmError("Couldn’t read \(url.lastPathComponent).")
            }
            film.context.insert(asset)
            try film.context.save()
        } catch {
            film.context.rollback()
            storage.deleteFile(at: path)
            if let thumbnail = asset.thumbnailFilePath { storage.deleteFile(at: thumbnail) }
            throw error
        }
    }
}
