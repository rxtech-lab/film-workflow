import AppKit
import AVFoundation
import CryptoKit
import SwiftData
import VideoEditorCore

@MainActor
struct StoryboardMediaResolver {
    let document: ProjectDocument
    var context: ModelContext { document.container.mainContext }

    func asset(_ id: UUID) throws -> ImportedAsset {
        guard let item = try context.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first,
              let url = item.resolveURL(), FileManager.default.isReadableFile(atPath: url.path)
        else { throw BoardError("Missing footage. Choose a replacement from the library.") }
        return item
    }

    static func video(_ url: URL, audio: Bool = false) async throws -> Double {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await asset.load(.isPlayable) else { throw BoardError("Choose a readable movie with a video track.") }
        let duration = try await track.load(.timeRange).end.seconds
        guard duration.isFinite, duration > 0 else { throw BoardError("Movie has no playable frames.") }
        if audio, try await asset.loadTracks(withMediaType: .audio).isEmpty {
            throw BoardError("This movie is silent. Turn off source audio.")
        }
        _ = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
        return duration
    }

    /// A render cache entry can disappear. Keep an independent package-owned
    /// movie and reuse it by render identity across boards.
    func preserve(_ url: URL, name: String, kind: ImportedAssetKind = .video, source: UUID? = nil,
                  render: UUID? = nil, signature: String? = nil) async throws -> StoryboardTake {
        if let render {
            let marker = "storyboard-render:" + render.uuidString
            if let existing = try context.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.originalPath == marker })).first,
               let local = existing.resolveURL(), FileManager.default.isReadableFile(atPath: local.path) {
                return StoryboardTake(asset: existing.id, label: name, source: source, render: render, signature: signature)
            }
        }
        if kind == .video { _ = try await Self.video(url) }
        else if kind != .image || NSImage(contentsOf: url) == nil { throw BoardError("Unreadable picture.") }
        let item = try await MediaImporter.importCopy(url: url, kind: kind, name: name, groupID: nil,
                                                       storage: document.storage, context: context)
        if let render { item.originalPath = "storyboard-render:" + render.uuidString }
        try context.save()
        return StoryboardTake(asset: item.id, label: name, source: source, render: render, signature: signature)
    }

    static func signature(_ sequence: SequenceProject) -> String {
        Data(SHA256.hash(data: sequence.timelineData)).base64EncodedString() + sequence.activeLanguage
    }

    func render(_ scene: StoryboardScene, board: StoryboardBoard, owner: UUID,
                progress: @escaping (Double?) -> Void) async throws -> StoryboardTake {
        guard let id = scene.source.project else { throw BoardError("Choose a linked project.") }
        if scene.method == .sequence {
            guard let sequence = try context.fetch(FetchDescriptor<SequenceProject>(predicate: #Predicate { $0.id == id })).first,
                  !sequence.timeline.isEmpty else { throw BoardError("Choose a non-empty source sequence.") }
            guard sequence.storyboardID != owner else { throw BoardError("A storyboard cannot use its own assembled sequence.") }
            let signature = Self.signature(sequence)
            let output = try await SequenceRenderService.render(sequence: sequence, document: document, preset: .h264) { progress($0.fraction) }
            return try await preserve(output.videoURL, name: sequence.name + " " + output.versionLabel,
                                      source: id, render: output.id, signature: signature)
        }
        guard scene.method == .remotion,
              let project = try context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first
        else { throw BoardError("Choose a Remotion project.") }
        // A first render writes Root.tsx, index.ts and tsconfig.json. Put them
        // into the fingerprint before rendering so approval starts up to date.
        let language = project.effectiveLanguage(project.activeLanguage)
        let directory = language.isEmpty ? project.projectDir : try project.prepareTranslationDirectory(for: language)
        try RemotionRuntime.shared.prepareProjectDirectory(directory)
        let output = try await RemotionRenderService.ensureRender(project: project, width: board.width, height: board.height,
            fps: project.compositionFps, context: context, preserveAlpha: project.transparentBackground) { _ in }
        return try await preserve(output.videoURL, name: project.name + " " + output.versionLabel,
                                  source: id, render: output.id, signature: output.sourceHash)
    }

    static func deletionConflict(_ item: LibraryItemID, in context: ModelContext) throws -> String? {
        guard item.kind == .imported else { return nil }
        for project in try context.fetch(FetchDescriptor<StoryboardProject>()) {
            let board = try project.read()
            if board.scenes.contains(where: { $0.sources.values.contains { $0.takes.contains { $0.asset == item.id } } }) {
                return "This footage is used in \(project.name). Remove its storyboard versions before deleting it."
            }
        }
        let source = DocumentMediaResolver.sourceID(.imported, item.id)
        for sequence in try context.fetch(FetchDescriptor<SequenceProject>()) where sequence.storyboardID != nil {
            if sequence.timeline.allClips.contains(where: { $0.source.id == source }) {
                return "This footage is used in the sequence \(sequence.name)."
            }
        }
        return nil
    }
}

@MainActor
enum StoryboardAssemblyService {
    struct Changed: Error {}
    static func assemble(_ project: StoryboardProject, in document: ProjectDocument,
                         snapshot: StoryboardBoard, finishCaptured: Bool = false,
                         save: (ModelContext) throws -> Void = { try $0.save() }) async throws -> SequenceProject {
        let board = try snapshot.validated()
        guard !board.scenes.isEmpty else { throw BoardError("Add scenes first.") }
        let media = StoryboardMediaResolver(document: document)
        let fps = Double(board.fps)
        let destination = SequenceProject(name: project.name)
        var timeline = Timeline(id: destination.id, width: board.width, height: board.height, fps: board.fps)
        let resolver = DocumentMediaResolver(document: document, width: board.width, height: board.height, fps: board.fps)
        guard let lane = timeline.tracks.firstIndex(where: { $0.kind == .video }) else { throw BoardError("Missing video track.") }
        for (scene, span) in zip(board.scenes, board.timing.spans) {
            try Task.checkCancellation()
            do {
                guard let take = scene.selected else { throw BoardError("Select approved footage first.") }
                let asset = try media.asset(take.asset)
                guard let url = asset.resolveURL(), asset.kindEnum != .audio else { throw BoardError("Missing visual media.") }
                let image = asset.kindEnum == .image
                let settings = scene.source
                let duration = Double(span.frames) / fps
                var length: Double?
                if image {
                    guard scene.method == .generate, NSImage(contentsOf: url)?.isValid == true else { throw BoardError("Invalid still.") }
                } else {
                    let end = try await StoryboardMediaResolver.video(url, audio: settings.audio)
                    guard settings.trim >= 0, settings.trim + duration <= end + 0.00001 else {
                        throw BoardError("Footage is too short. Reduce duration or trim, or regenerate.")
                    }
                    length = end
                }
                let clip = scene.clip(asset: asset, start: Double(span.start) / fps, duration: duration, length: length)
                _ = try await resolver.resolve(clip.source)
                timeline.tracks[lane].clips.append(clip)
            } catch is CancellationError { throw CancellationError() }
            catch { throw BoardError("\(scene.title) — \(error.localizedDescription)") }
        }
        guard Int((timeline.duration * fps).rounded()) == board.timing.total else { throw BoardError("Inconsistent film duration.") }
        try Task.checkCancellation()
        guard project.modelContext != nil, !project.isDeleted else { throw BoardError("Storyboard was removed.") }
        guard finishCaptured || project.board.revision == board.revision else { throw Changed() }
        destination.timeline = timeline
        destination.timelineData = try TimelineCodec.encode(timeline)
        destination.storyboardID = project.id
        destination.storyboardRevision = board.revision
        destination.groupID = project.groupID
        let context = media.context
        context.insert(destination)
        do {
            try Task.checkCancellation()
            try save(context)
        } catch { context.delete(destination); throw error }
        return destination
    }
}
