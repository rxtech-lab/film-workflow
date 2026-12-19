import CoreGraphics
import Foundation
import SwiftData
import VideoEditorCore

extension ProjectStorage {
    var blenderRoot: URL { absoluteURL(for: "Media/Blender") }

    func blenderFolder(for id: UUID) -> URL {
        blenderRoot.appendingPathComponent(id.uuidString)
    }

    func containsBlenderFile(_ url: URL) -> Bool {
        guard let path = relativePath(for: url), path == "Media/Blender" || path.hasPrefix("Media/Blender/") else { return false }
        // resolvingSymlinksInPath can miss a linked parent when the final
        // directory does not exist yet. Check each existing component instead.
        var current = packageURL
        for component in path.split(separator: "/") {
            current.appendPathComponent(String(component))
            var info = stat()
            guard lstat(current.path, &info) == 0 else { return errno == ENOENT }
            if info.st_mode & S_IFMT == S_IFLNK { return false }
        }
        return true
    }

    /// A job never writes into the active movie. Staging on the package's
    /// volume lets publication rename even multi-GB movies without a copy.
    func blenderJob(_ id: UUID) throws -> URL {
        let directory = blenderRoot.appendingPathComponent(".job-" + id.uuidString)
        guard containsBlenderFile(directory) else { throw BlenderFailure("Invalid 3D film media folder.") }
        try FileManager.default.createDirectory(at: blenderRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    /// Resolvers and running exports retain their ProjectStorage. Keep a shared
    /// lock for that lifetime. Only a fresh, exclusive opener may collect old
    /// generations, including output orphaned between rename and commit.
    @MainActor func recoverBlenderMedia(context: ModelContext) {
        guard blenderLease == nil else { return }
        let fm = FileManager.default
        guard containsBlenderFile(blenderRoot),
              (try? fm.createDirectory(at: blenderRoot, withIntermediateDirectories: true)) != nil else { return }
        let fd = open(blenderRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return }
        let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        blenderLease = lease
        guard flock(lease.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = flock(lease.fileDescriptor, LOCK_SH)
            return
        }
        defer { _ = flock(lease.fileDescriptor, LOCK_SH) }
        func contents(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isSymbolicLinkKey]))?.filter {
                (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
            } ?? []
        }
        let folders = contents(blenderRoot)
        guard !folders.isEmpty, let assets = try? context.fetch(FetchDescriptor<ImportedAsset>()),
              !assets.contains(where: { $0.isBlender && $0.blenderLink == nil }) else { return }
        var referenced = Set(assets.flatMap {
            [$0.relativePath, $0.thumbnailFilePath, $0.blenderLink?.movie?.relativePath, $0.blenderLink?.managedSource?.relativePath]
                + ($0.blenderLink?.translations ?? []).map(\.movie?.relativePath)
        }.compactMap { $0 })
        // An older version may have been imported separately as referenced
        // footage. Its bookmark can follow a renamed or moved film package.
        func retainReference(_ url: URL) {
            if let path = relativePath(for: url) { referenced.insert(path) }
            // An ordinary import can also point to an alias outside the
            // package. Keep its target even when the user linked a symlink.
            if let path = relativePath(for: url.resolvingSymlinksInPath()) { referenced.insert(path) }
        }
        for asset in assets where asset.isReferenced {
            if !asset.originalPath.isEmpty { retainReference(URL(fileURLWithPath: asset.originalPath)) }
            var stale = false
            if let bookmark = asset.bookmarkData,
               let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                  bookmarkDataIsStale: &stale) {
                retainReference(url)
            }
        }
        for folder in folders where folder.hasDirectoryPath {
            let name = folder.lastPathComponent
            if name.hasPrefix(".job-"), UUID(uuidString: String(name.dropFirst(5))) != nil {
                guard !referenced.contains(where: { $0.hasPrefix("Media/Blender/\(name)/") }) else { continue }
                try? fm.removeItem(at: folder)
                continue
            }
            guard UUID(uuidString: name) != nil else { continue }
            for sub in contents(folder) {
                if sub.lastPathComponent == "Thumbnail.jpg", !sub.hasDirectoryPath,
                   let path = relativePath(for: sub), !referenced.contains(path) {
                    try? fm.removeItem(at: sub)
                }
                if sub.lastPathComponent == "Sources", sub.hasDirectoryPath {
                    for file in contents(sub) where !file.hasDirectoryPath && file.isBlenderProject {
                        guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                              let path = relativePath(for: file), !referenced.contains(path) else { continue }
                        try? fm.removeItem(at: file)
                        let cache = file.deletingPathExtension().appendingPathExtension("json")
                        if containsBlenderFile(cache), BlenderFingerprint(cache) != nil {
                            try? fm.removeItem(at: cache)
                        }
                    }
                }
                guard sub.lastPathComponent == "Renders", sub.hasDirectoryPath else { continue }
                for file in contents(sub) where !file.hasDirectoryPath && ["mov", "jpg"].contains(file.pathExtension) {
                    guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                          let path = relativePath(for: file), !referenced.contains(path) else { continue }
                    try? fm.removeItem(at: file)
                }
            }
        }
    }
}

private extension BlenderTiming {
    init(_ scene: BlenderScene, frameCount: Int) {
        self.init(scene: scene.name, first: scene.first, last: scene.last, step: scene.step,
                  fpsNumerator: scene.fpsNumerator, fpsDenominator: scene.fpsDenominator,
                  frameCount: frameCount)
    }
}

@MainActor
enum BlenderPublication {
    /// No suspension between reading the current cuts and committing their
    /// new bounds. A failed save only rolls back this publication.
    static func publish(_ result: BlenderRenderResult, to asset: ImportedAsset, job: UUID,
                        fingerprint: BlenderFingerprint, expected: BlenderLink,
                        context: ModelContext, commit: (ModelContext) throws -> Void = { try $0.save() }) throws {
        try Task.checkCancellation()
        guard asset.modelContext === context, !asset.isDeleted, expected.withoutLanguages == asset.blenderLink?.withoutLanguages,
              expected.inspected == fingerprint,
              expected.scene == result.scene,
              result.frameCount == result.scene.frameCount, result.frameCount > 0 else {
            throw BlenderFailure("The asset or render settings changed. Render again.")
        }
        guard let byteCount = BlenderFingerprint(result.movieURL)?.size, byteCount > 0 else {
            throw BlenderFailure("The rendered 3D film movie is unavailable.")
        }
        try context.save()
        let scene = result.scene
        let timing = BlenderTiming(scene, frameCount: result.frameCount)
        let previous = expected.movie?.timing
        // MCP edits use a separate context. A registered model can still carry
        // the earlier cut before SwiftData delivers the merge notification.
        let reader = ModelContext(context.container)
        let id = asset.id
        guard let saved = try reader.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first,
              saved.blenderLink?.withoutLanguages == expected.withoutLanguages, saved.originalPath == asset.originalPath else {
            throw BlenderFailure("The linked asset changed during rendering. Render again.")
        }
        let persisted = try reader.fetch(FetchDescriptor<SequenceProject>())
        let updates = try BlenderCompatibility.updates(for: id, previous: previous, proposed: timing, sequences: persisted)
        let sequences = try context.fetch(FetchDescriptor<SequenceProject>())
        let live = Dictionary(uniqueKeysWithValues: sequences.map { ($0.persistentModelID, $0) })
        guard persisted.count == sequences.count,
              persisted.allSatisfy({ live[$0.persistentModelID]?.timelineData == $0.timelineData }) else {
            throw BlenderFailure("The timeline changed in another editor. Review the latest cuts and render again.")
        }
        let storage = ProjectStorage.for(model: asset)
        let folder = storage.blenderFolder(for: asset.id).appendingPathComponent("Renders")
        let movie = folder.appendingPathComponent(job.uuidString + ".mov")
        let thumbnail = folder.appendingPathComponent(job.uuidString + ".jpg")
        let fm = FileManager.default
        guard storage.containsBlenderFile(folder), let path = storage.relativePath(for: movie) else {
            throw BlenderFailure("Invalid film package path.")
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var next = expected.adoptingLanguages(of: asset.blenderLink)
        next.movie = BlenderMovie(relativePath: path, fingerprint: fingerprint, timing: timing,
                                  scene: scene, transparent: expected.transparent, byteCount: byteCount)
        next.failure = nil
        next.incompatible = false
        let data = try JSONEncoder().encode(next)
        try fm.moveItem(at: result.movieURL, to: movie)
        var thumbnailMoved = false
        do {
            try fm.moveItem(at: result.thumbnailURL, to: thumbnail)
            thumbnailMoved = true
            try Task.checkCancellation()
            guard fingerprint == BlenderFingerprint(asset.blenderSourceURL()) else {
                throw BlenderFailure("Source Changed. Render again to use the latest save.")
            }
            asset.relativePath = path
            asset.thumbnailFilePath = storage.relativePath(for: thumbnail)
            asset.externalSourceData = data
            asset.setDimensions(scene)
            asset.updatedAt = Date()
            for (row, bytes) in updates {
                let sequence = live[row.persistentModelID]
                sequence?.timelineData = bytes
                sequence?.updatedAt = asset.updatedAt
            }
            do { try commit(context) } catch {
                context.rollback()
                throw error
            }
        } catch {
            try? fm.removeItem(at: movie)
            if thumbnailMoved { try? fm.removeItem(at: thumbnail) }
            throw error
        }
        BlenderCompatibility.refreshUndo(for: asset.id, previous: previous, proposed: timing, sequences: sequences)
    }

    /// A language render never changes cuts: it must match the original's timing,
    /// and only replaces that language's movie.
    static func publishTranslation(_ result: BlenderRenderResult, to asset: ImportedAsset, language: String,
                                   texts: [String: String], job: UUID, fingerprint: BlenderFingerprint,
                                   context: ModelContext) throws {
        try Task.checkCancellation()
        guard asset.modelContext === context, !asset.isDeleted, var link = asset.blenderLink,
              link.inspected == fingerprint, link.scene == result.scene,
              link.translation(language)?.texts == texts,
              result.frameCount == result.scene.frameCount, result.frameCount > 0,
              fingerprint == BlenderFingerprint(asset.blenderSourceURL()) else {
            throw BlenderFailure("The 3D film or its translation changed during rendering. Render again.")
        }
        guard let byteCount = BlenderFingerprint(result.movieURL)?.size, byteCount > 0 else {
            throw BlenderFailure("The rendered 3D film movie is unavailable.")
        }
        let storage = ProjectStorage.for(model: asset)
        let folder = storage.blenderFolder(for: asset.id).appendingPathComponent("Renders")
        let movie = folder.appendingPathComponent(job.uuidString + ".mov")
        guard storage.containsBlenderFile(folder), let path = storage.relativePath(for: movie) else {
            throw BlenderFailure("Invalid film package path.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.moveItem(at: result.movieURL, to: movie)
        do {
            let rendered = BlenderMovie(relativePath: path, fingerprint: fingerprint,
                                        timing: BlenderTiming(result.scene, frameCount: result.frameCount),
                                        scene: result.scene, transparent: link.transparent, byteCount: byteCount)
            link.updateTranslation(language) {
                $0.movie = rendered
                $0.renderedTexts = texts
                $0.failure = nil
            }
            try asset.setBlenderLink(link)
            asset.updatedAt = Date()
            try context.save()
        } catch {
            context.rollback()
            try? fm.removeItem(at: movie)
            throw error
        }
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
            guard let asset = try reader.fetch(descriptor).first ?? pending, asset.isBlender else { continue }
            guard let url = asset.resolveURL(), let link = asset.blenderLink, let movie = link.movie,
                  let file = BlenderFingerprint(url), file.size == movie.byteCount else {
                throw BlenderFailure("Render “\(asset.name)” in Film Studio before exporting. Its rendered movie is unavailable.")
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
            guard storage.containsBlenderFile(url), BlenderFingerprint(url) == fingerprint else {
                throw BlenderFailure("The selected 3D film render changed or is missing. Review the sequence and render again.")
            }
        }
    }
}
