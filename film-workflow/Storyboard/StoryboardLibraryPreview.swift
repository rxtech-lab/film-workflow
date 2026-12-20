import Foundation
import VideoEditorCore

/// An in-memory cut for the library. Unfilled scenes retain their time on
/// both the filmstrip and the player without creating a sequence in the film.
struct StoryboardLibraryPreview: Hashable {
    let timeline: Timeline
    let slates: [String: [TextCue]]

    @MainActor
    init?(_ project: StoryboardProject, index: LibraryIndex) {
        let board = project.board
        guard !board.scenes.isEmpty else { return nil }
        let fps = Double(board.fps)
        var picture = Track(id: project.id, kind: .video, name: project.name)
        var titles = Track(id: board.revision, kind: .caption, name: "Scenes")
        var slates: [String: [TextCue]] = [:]
        for (scene, span) in zip(board.scenes, board.timing.spans) {
            let duration = Double(span.frames) / fps
            let start = Double(span.start) / fps
            if let take = scene.selected, let asset = index.imported(take.asset),
               let url = asset.resolveURL(), FileManager.default.isReadableFile(atPath: url.path),
               asset.kindEnum == .image || (asset.kindEnum == .video &&
                   (asset.durationSeconds <= 0 || asset.durationSeconds + 0.00001 >= scene.source.trim + duration)) {
                picture.clips.append(scene.clip(id: scene.id, asset: asset, start: start, duration: duration,
                                                length: asset.durationSeconds > 0 ? asset.durationSeconds : nil))
            } else {
                let title = scene.title.isEmpty ? String(localized: "Untitled Scene") : scene.title
                let source = ClipSource(id: "slate:\(scene.id)", kind: .captions, displayName: title)
                slates[source.id] = [TextCue(start: 0, end: duration, text: title)]
                titles.clips.append(Clip(id: scene.id, source: source, start: start, duration: duration,
                                         text: TextStyle(fontSize: 0.12, backgroundOpacity: 0, verticalPosition: 0.5)))
            }
        }
        self.slates = slates
        timeline = Timeline(id: project.id, width: board.width, height: board.height, fps: board.fps,
                            tracks: [titles, picture])
    }
}

extension StoryboardScene {
    /// Shared by the live preview and the validated, editable assembly.
    @MainActor
    func clip(id: UUID = UUID(), asset: ImportedAsset, start: Double, duration: Double, length: Double?) -> Clip {
        let image = asset.kindEnum == .image
        let media = ClipSource(id: DocumentMediaResolver.sourceID(.imported, asset.id),
                               kind: image ? .image : .video, displayName: title)
        let settings = source
        let crop = settings.framing == .crop
        let transform = ClipTransform(fit: settings.framing == .fit ? .fit : .fill,
                                      scale: crop ? settings.zoom : 1, offsetX: crop ? settings.offset : 0)
        return Clip(id: id, source: media, start: start, duration: duration,
                    inPoint: image ? 0 : settings.trim, sourceDuration: image ? nil : length,
                    volume: settings.audio && !image ? 1 : 0, transform: transform)
    }
}
