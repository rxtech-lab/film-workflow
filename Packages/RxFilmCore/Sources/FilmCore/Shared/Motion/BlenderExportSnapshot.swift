import CoreGraphics
import Foundation
import SwiftData
import VideoEditorCore

extension BlenderTiming {
    init(_ scene: BlenderScene, frameCount: Int) {
        self.init(scene: scene.name, first: scene.first, last: scene.last, step: scene.step,
                  fpsNumerator: scene.fpsNumerator, fpsDenominator: scene.fpsDenominator,
                  frameCount: frameCount)
    }
}

private extension BlenderLink {
    // A missing external texture can fail a render without changing the
    // scene file or its settings. Keep the last good movie behind confirmation.
    var requiresExportReview: Bool { needsRender || failure != nil || incompatible }
}

struct BlenderExportSnapshot {
    let timeline: Timeline
    /// Retain the shared directory lease while a confirmation is open, too.
    let storage: ProjectStorage
    private(set) var media: [UUID: ResolvedMedia] = [:]
    private(set) var outdated: [String] = []
    private var pinnedFiles: [URL: BlenderFingerprint] = [:]

    /// Each published movie has a unique generation UUID in its path.
    /// The editor sees private clones with different absolute paths and
    /// inodes, so only the versioned relative path and size cross the pipe.
    var reviewedMovies: [String: Int64] {
        var versions: [String: Int64] = [:]
        for (url, fingerprint) in pinnedFiles {
            if let path = storage.relativePath(for: url) { versions[path] = fingerprint.size }
        }
        return versions
    }

    /// With a `language`, 3D films that have a matching render of that language export it instead.
    init(timeline: Timeline, context: ModelContext, language: String = "") throws {
        self.timeline = timeline
        storage = ProjectStorage.forContainer(context.container)
        // Read the committed generation, even when another context started
        // this export before it received the editor's save notification.
        let reader = ModelContext(context.container)
        var checked = Set<UUID>()
        var timings: [UUID: BlenderTiming] = [:]
        for clip in timeline.renderedClips {
            guard let (prefix, id) = DocumentMediaResolver.parse(clip.source.id), prefix == .imported else { continue }
            if !checked.insert(id).inserted {
                try timings[id]?.validateForExport(clip)
                continue
            }
            let descriptor = FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })
            let pending = context.hasChanges ? try context.fetch(descriptor).first : nil
            guard let asset = try reader.fetch(descriptor).first ?? pending else { continue }
            // During the first edit of an older take, only the pending model
            // may have the draft. Always pin the committed movie, if present.
            let pendingDraft = pending?.realityDraft
            if !asset.isBlender, let draft = asset.realityDraft ?? pendingDraft {
                let scene = draft.realityKit.scene
                try scene.validate()
                let timing = BlenderTiming(scene, frameCount: scene.frameCount)
                guard asset.relativePath != nil else {
                    throw BlenderFailure("Render “\(asset.name)” in FlowcyCut before exporting.")
                }
                guard let (url, file) = asset.realityMovie(for: draft) else {
                    throw BlenderFailure("Render “\(asset.name)” in FlowcyCut before exporting. Its rendered movie is unavailable.")
                }
                try timing.validateForExport(clip)
                timings[id] = timing
                if !draft.rendered || pendingDraft?.rendered == false { outdated.append(asset.name) }
                media[id] = .file(url, naturalDuration: timing.duration,
                                  naturalSize: CGSize(width: scene.width, height: scene.height))
                pinnedFiles[url] = file
                continue
            }
            guard asset.isBlender else { continue }
            guard let url = asset.resolveURL(), let link = asset.blenderLink, let movie = link.movie,
                  let file = BlenderFingerprint(url), file.size == movie.byteCount else {
                throw BlenderFailure("Render “\(asset.name)” in FlowcyCut before exporting. Its rendered movie is unavailable.")
            }
            try movie.scene.validate()
            guard movie.timing == BlenderTiming(movie.scene, frameCount: movie.scene.frameCount) else {
                throw BlenderCompatibilityError.invalidTiming
            }
            try movie.timing.validateForExport(clip)
            timings[id] = movie.timing
            if link.requiresExportReview || pending?.blenderLink?.requiresExportReview == true ||
                BlenderFingerprint(asset.blenderSourceURL()) != movie.fingerprint {
                outdated.append(asset.name)
            }
            var exported = (url, file)
            if !language.isEmpty, let translated = asset.blenderURL(language: language),
               let translatedFile = BlenderFingerprint(translated) {
                if let translation = link.translation(language), link.needsRender(translation) {
                    outdated.append("\(asset.name) (\(ProjectLanguageBadge.shortCode(language)))")
                }
                exported = (translated, translatedFile)
            }
            media[id] = .file(exported.0, naturalDuration: movie.timing.duration,
                              naturalSize: CGSize(width: movie.scene.width, height: movie.scene.height))
            pinnedFiles[exported.0] = exported.1
        }
    }

    /// A compatible render can change the trim limit during confirmation.
    /// Accept that metadata update alone and export the original cut and file.
    func validate(for current: Timeline, in storage: ProjectStorage) throws {
        var reviewed = timeline
        if reviewed != current {
            for t in reviewed.tracks.indices where current.tracks.indices.contains(t) {
                for c in reviewed.tracks[t].clips.indices where current.tracks[t].clips.indices.contains(c) {
                    let source = reviewed.tracks[t].clips[c].source
                    guard let (prefix, id) = DocumentMediaResolver.parse(source.id),
                          prefix == .imported, media[id] != nil else { continue }
                    reviewed.tracks[t].clips[c].sourceDuration = current.tracks[t].clips[c].sourceDuration
                }
            }
        }
        guard storage === self.storage, reviewed == current else {
            throw BlenderFailure("The edit changed before export. Review the sequence and render again.")
        }
        for (url, fingerprint) in pinnedFiles {
            guard storage.contains3DMovie(url), BlenderFingerprint(url) == fingerprint else {
                throw BlenderFailure("The selected 3D film render changed or is missing. Review the sequence and render again.")
            }
        }
    }
}
