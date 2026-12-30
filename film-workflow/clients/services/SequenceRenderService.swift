import FilmCoreProtocol
import Foundation
import SwiftData
import VideoEditorCore

/// Where a sequence render goes: kept in the film as a version, or written
/// to a folder the user picked.
enum SequenceRenderDestination: Equatable {
    case film
    case folder(URL)
}

enum SequenceRenderOutput {
    case version(SequenceRender)
    /// A movie in a chosen folder, with any caption files written beside it.
    case file(URL, captionFiles: [URL])

    var url: URL {
        switch self {
        case .version(let render): return render.videoURL
        case .file(let url, _): return url
        }
    }

    var captionFiles: [URL] {
        switch self {
        case .version(let render): return render.captionFileURLs
        case .file(_, let files): return files
        }
    }
}

enum SequenceRenderProgress: Equatable {
    case preparingRemotion(clipIndex: Int, total: Int, RenderProgress)
    case exporting(Double)
    /// Rewriting the movie with subtitle tracks; short and indeterminate.
    case embeddingCaptions
    case writingCaptions
    case finalizing

    var label: String {
        switch self {
        case .preparingRemotion(let i, let n, let p):
            return String(localized: "Rendering Remotion clip \(i + 1) of \(n)") + (p.detail.map { " · \($0)" } ?? "")
        case .exporting: return String(localized: "Exporting sequence")
        case .embeddingCaptions: return String(localized: "Embedding captions")
        case .writingCaptions: return String(localized: "Writing caption files")
        case .finalizing: return String(localized: "Finalizing")
        }
    }

    var fraction: Double? {
        switch self {
        case .preparingRemotion(let i, let n, let p):
            let per = 1.0 / Double(max(1, n))
            return (Double(i) + (p.fraction ?? 0)) * per * 0.5
        case .exporting(let f): return 0.5 + f * 0.5
        case .embeddingCaptions, .writingCaptions: return nil
        case .finalizing: return 1
        }
    }
}

/// Renders a sequence with MotionSwift (Remotion clips nested live) and records the result
/// as a new `SequenceRender` version.
@MainActor
enum SequenceRenderService {
    static func renders(for sequence: SequenceProject, context: ModelContext) -> [SequenceRender] {
        let id = sequence.id
        let descriptor = FetchDescriptor<SequenceRender>(
            predicate: #Predicate { $0.sequenceID == id },
            sortBy: [SortDescriptor(\.versionNumber, order: .reverse)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    static func remotionProjects(in sequence: SequenceProject, context: ModelContext) -> [RemotionProject] {
        var ids: [UUID] = []
        for clip in sequence.timeline.renderedClips where clip.source.kind == .remotion {
            if let (prefix, uuid) = DocumentMediaResolver.parse(clip.source.id), prefix == .remotion, !ids.contains(uuid) {
                ids.append(uuid)
            }
        }
        return ids.compactMap { id in
            try? context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first
        }
    }

    /// Renders into the film as a new version with the default H.264 + AAC options.
    @discardableResult
    static func render(
        sequence: SequenceProject,
        document: ProjectDocument,
        preset: TimelineExporter.Preset,
        onProgress: @escaping @MainActor (SequenceRenderProgress) -> Void
    ) async throws -> SequenceRender {
        guard case .version(let render) = try await render(
            sequence: sequence, document: document, options: TimelineExporter.Options(video: preset), destination: .film, onProgress: onProgress
        ) else { preconditionFailure("film destination always yields a version") }
        return render
    }

    /// Renders `sequence` with `options`. `.film` records the file as the next
    /// version; `.folder` writes `<name>.<ext>` there and records nothing.
    ///
    /// `captions` says which languages the caption clips deliver in the way
    /// `options.captions` asks: burned in, as subtitle tracks muxed after the
    /// export, or as files beside the movie — files can also accompany a
    /// burned-in or embedded render. Without caption clips on the timeline
    /// nothing caption-related happens. Without a `language` the sequence
    /// renders in the one it is set to.
    @discardableResult
    static func render(
        sequence: SequenceProject,
        language: String? = nil,
        document: ProjectDocument,
        options: TimelineExporter.Options,
        captions: CaptionRenderRequest = CaptionRenderRequest(),
        destination: SequenceRenderDestination,
        blenderSnapshot: BlenderExportSnapshot? = nil,
        onProgress: @escaping @MainActor (SequenceRenderProgress) -> Void
    ) async throws -> SequenceRenderOutput {
        // Work in the context that owns `sequence`: an MCP call's context holds
        // edits the window's main context may not have merged yet.
        let context = sequence.modelContext ?? document.container.mainContext
        // The sheet can be waiting for confirmation while a replacement
        // finishes. Export the versions the user reviewed, never a mix.
        let language = language ?? sequence.activeLanguage
        let snapshot = try blenderSnapshot ?? BlenderExportSnapshot(timeline: sequence.timeline, context: context, language: language)
        try snapshot.validate(for: sequence.timeline, in: document.storage)
        if blenderSnapshot == nil, !snapshot.outdated.isEmpty {
            throw BlenderFailure("Review the previous 3D renders for \(snapshot.outdated.joined(separator: ", ")) in the render sheet before exporting.")
        }
        guard let session = document.session else { throw RPCError.disconnected }
        var params: [String: JSONValue] = [
            "sequenceID": .string(sequence.id.uuidString),
            "language": .string(language),
            "options": try .encode(options.normalized),
            "captions": try .encode(captions),
            "blenderMovies": try .encode(snapshot.reviewedMovies)
        ]
        if case .folder(let folder) = destination { params["outputDir"] = .string(folder.path) }
        let stopObserving = session.observeRender(sequenceID: sequence.id) { fraction in
            if fraction >= 0.99, SequenceCaptionSources.hasCaptions(in: sequence) {
                if options.captions == .embedded { onProgress(.embeddingCaptions) }
                if captions.writesFiles(for: options.captions) { onProgress(.writingCaptions) }
            } else {
                onProgress(.exporting(fraction))
            }
        }
        defer { stopObserving() }
        onProgress(.exporting(0))
        let result: JSONValue
        do {
            result = try await session.call("sequence.render", params: params)
        } catch let error as RPCError where error.code == RPCError.cancelled.code {
            throw CancellationError()
        }
        onProgress(.finalizing)
        if case .folder = destination, let path = result["path"]?.string {
            let captions = result["captionFiles"]?.array?.compactMap(\.string) ?? []
            return .file(URL(fileURLWithPath: path), captionFiles: captions.map { URL(fileURLWithPath: $0) })
        }
        guard let id = result["renderID"]?.string.flatMap(UUID.init(uuidString:)),
              let row = try document.container.mainContext.fetch(
                FetchDescriptor<SequenceRender>(predicate: #Predicate { $0.id == id })
              ).first else {
            throw MotionSwiftEngine.Failure("The exported version could not be loaded from the film.")
        }
        return .version(row)
    }

    /// `<name>.<ext>` in `folder`, or `<name> 2.<ext>`, `<name> 3.<ext>`… when taken.
    static func unusedFileURL(in folder: URL, name: String, ext: String) -> URL {
        let base = name.replacingOccurrences(of: "[/:]", with: "-", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = base.isEmpty || base.hasPrefix(".") ? "Sequence" : base
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent("\(stem).\(ext)")
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(stem) \(counter).\(ext)")
            counter += 1
        }
        return candidate
    }

    static func delete(_ render: SequenceRender, context: ModelContext) {
        let storage = ProjectStorage.forContainer(context.container)
        storage.deleteFile(at: render.filePath)
        if let thumbnail = render.thumbnailFilePath { storage.deleteFile(at: thumbnail) }
        for path in render.captionFilePaths { storage.deleteFile(at: path) }
        context.delete(render)
    }

    static func deleteAll(for sequence: SequenceProject, context: ModelContext) {
        for render in renders(for: sequence, context: context) { delete(render, context: context) }
        ProjectStorage.forContainer(context.container).removeDirectory(
            ProjectStorage.forContainer(context.container).sequenceRenderDir(sequenceID: sequence.id)
        )
    }

    /// Copies the movie, and any caption files with it, renamed to the
    /// destination's stem so `Cut-v3.mp4` gets `Cut-v3.en.srt` beside it.
    static func export(_ render: SequenceRender, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.copyItem(at: render.videoURL, to: destination)
        let sourceStem = render.videoURL.deletingPathExtension().lastPathComponent
        let destinationStem = destination.deletingPathExtension().lastPathComponent
        for file in render.captionFileURLs where fm.fileExists(atPath: file.path) {
            let suffix = file.lastPathComponent.dropFirst(sourceStem.count)
            let target = destination.deletingLastPathComponent().appendingPathComponent(destinationStem + suffix)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: file, to: target)
        }
    }
}
