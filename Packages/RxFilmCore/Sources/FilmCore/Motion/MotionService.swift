import CryptoKit
import FilmCoreProtocol
import FilmMotionRuntime
import Foundation
import SwiftData
import VideoEditorCore

/// The document resolver runs on the model actor, never on a frame worker.
/// All paths and media bytes used for export are frozen before encoding.
@MainActor
final class MotionService {
    private let document: ProjectDocument
    private var context: ModelContext { document.container.mainContext }
    private var storage: ProjectStorage { document.storage }
    typealias Parameters = [String: JSONValue]
    typealias Notify = @MainActor (String, JSONValue) -> Void

    init(document: ProjectDocument) {
        self.document = document
        _ = Self.installAssets
    }

    private static let installAssets: Void = {
        // Render farms and isolated integration tests can supply a separate,
        // read-only copy of the marketplace installation.
        let root = ProcessInfo.processInfo.environment["FILMSTUDIO_MARKETPLACE_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileStorage.marketplaceDir
        MarketplaceFonts.registerInstalled(root: root)
        InstalledModifierLoader.reload(root: root)
        FilmMotionCompiler.installProcessor()
    }()

    func call(_ method: String, params: Parameters, notify: @escaping Notify) async throws -> JSONValue {
        let language = params["language"]?.string
        if let language, !language.isEmpty,
           language.range(of: #"^[A-Za-z0-9]+(-[A-Za-z0-9]+)*$"#, options: .regularExpression) == nil {
            throw RPCError.invalidParams("Expected a language code.")
        }
        switch method {
        case "remotion.edit", "remotion.screenshot", "remotion.render",
             "remotion.readFiles", "remotion.writeFiles", "remotion.editFiles":
            return try await remotion(method, params: params, notify: notify)
        case "sequence.render", "sequence.previewSnapshot": break
        default: throw RPCError(-32601, "method.notFound")
        }
        guard let id = params["sequenceID"]?.string.flatMap(UUID.init(uuidString:)),
              let sequence = try context.fetch(FetchDescriptor<SequenceProject>(predicate: #Predicate { $0.id == id })).first else {
            throw RPCError.invalidParams("Sequence not found.")
        }
        let revision = params["sequenceRevision"]?.int ?? 0
        if let expected = params["expectedSequenceRevision"]?.int, expected != revision {
            throw RPCError(-32020, "sequence.conflict", data: .object(["sequenceRevision": .int(revision)]))
        }
        let languageCode = language ?? sequence.activeLanguage
        let timeline = sequence.timeline
        var resolver = DocumentMediaResolver(document: document, width: timeline.width, height: timeline.height,
                                              fps: timeline.fps, language: languageCode)
        if method == "sequence.previewSnapshot" {
            let known = try params["knownSourceVersions"]?.decode([String: String].self) ?? [:]
            let sources = await MotionSequenceEngine.resolvedSources(for: timeline, document: document,
                                                                     resolver: resolver, language: languageCode)
            let prepared = await MotionSequenceEngine.probe(sources, timeline: timeline, blenderRoot: storage.blenderRoot)
            try Task.checkCancellation()
            let manifest = prepared.manifest(for: timeline)
            let versions = try await Self.versions(for: manifest)
            let changed = manifest.filter { versions[$0.key] != known[$0.key] }
            return try .encode(SequencePreviewSnapshot(
                sequenceID: id, sequenceRevision: revision, previewRevision: params["previewRevision"]?.int ?? revision,
                language: languageCode, timeline: .encode(timeline), sources: changed, sourceVersions: versions
            ))
        }
        let review = try BlenderExportSnapshot(timeline: timeline, context: context, language: languageCode)
        if let expected = try params["blenderMovies"]?.decode([String: Int64].self) {
            guard expected == review.reviewedMovies else {
                throw BlenderFailure("The reviewed 3D render changed. Review the latest version before export.")
            }
        } else if !review.outdated.isEmpty {
            throw BlenderFailure("Review these outdated 3D renders in FlowcyCut before export: " + review.outdated.joined(separator: ", "))
        }
        resolver.blenderMovies = review.media
        var options = try Self.options(params)
        if !SequenceCaptionSources.hasCaptions(in: sequence) { options.captions = .none }
        let request = try (params["captions"]?.decode(CaptionRenderRequest.self) ?? CaptionRenderRequest())
            .narrowed(to: SequenceCaptionSources.availableLanguages(in: sequence, context: context))
        let captions = PreparedRenderCaptions(sequence: sequence, context: context, options: options, request: request)
        let cut = options.burnsInCaptions && request.burnInLanguages != [""]
            ? SequenceCaptionSources.timeline(timeline, burningIn: request.burnInLanguages) : timeline
        let sources = await MotionSequenceEngine.resolvedSources(for: cut, document: document,
                                                                 resolver: resolver, language: languageCode)
        return try await render(id: id, revision: revision, name: sequence.name, language: languageCode,
                                timeline: cut, sources: sources, params: params, options: options, captions: captions, notify: notify)
    }

    /// The digest covers cues, nested source text and resolved media metadata.
    /// Include file identity so an atomic replacement at the same path also
    /// invalidates the input without reading a whole movie on each trim.
    @concurrent
    private static func versions(for manifest: [String: PreviewSource]) async throws -> [String: String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try manifest.mapValues { source in
            try Task.checkCancellation()
            var digest = SHA256()
            digest.update(data: try encoder.encode(source))
            if let path = source.path, let identity = BlenderFingerprint(URL(fileURLWithPath: path)) {
                digest.update(data: try encoder.encode(identity))
            }
            if let directory = source.publicDirectory {
                try RemotionSourceHasher.addFiles(in: URL(fileURLWithPath: directory), to: &digest)
            }
            return Data(digest.finalize()).base64EncodedString()
        }
    }

    private static func options(_ params: Parameters) throws -> TimelineExporter.Options {
        if let raw = params["options"] {
            guard let options = try? raw.decode(TimelineExporter.Options.self),
                  options.video != nil || options.audio != nil else {
                throw RPCError.invalidParams("Invalid timeline export options.")
            }
            return options.normalized
        }
        guard let preset = TimelineExporter.VideoCodec(rawValue: params["preset"]?.string ?? "h264"),
              let container = TimelineExporter.Container(rawValue: params["container"]?.string ?? "mp4"),
              container.holdsVideo else {
            throw RPCError.invalidParams("Expected h264/hevc and mp4/mov.")
        }
        let audio = params["includeAudio"]?.bool ?? true
        let captions = params["includeCaptions"]?.bool ?? true
        return TimelineExporter.Options(video: preset, audio: audio ? .aac : nil, container: container,
                                        captions: captions ? .burnIn : .none)
    }

    /// Separate graphical editor source edits from the scaffold. A new
    /// translation starts with the same root and public assets as its original.
    private func remotion(_ method: String, params: Parameters, notify: @escaping Notify) async throws -> JSONValue {
        guard let id = params["footageID"]?.string.flatMap(UUID.init(uuidString:)),
              let project = try context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first else {
            throw RPCError.invalidParams("Remotion project not found.")
        }
        let language = params["language"]?.string ?? project.activeLanguage
        let fm = FileManager.default
        if ["remotion.edit", "remotion.writeFiles", "remotion.editFiles"].contains(method) {
            return try changeFiles(of: project, language: language, method: method, params: params)
        }
        let effective = project.effectiveLanguage(language)
        let sources = try MotionSequenceEngine.nestedProject(project, language: effective).files
        if method == "remotion.readFiles" {
            let paths = params["paths"]?.array?.compactMap(\.string) ?? sources.keys.sorted()
            let files: [JSONValue] = try paths.map { path in
                guard let source = sources[path] else { throw RPCError.invalidParams("File not found: \(path)") }
                return .object(["path": .string(path), "source": .string(source)])
            }
            return .object(["footageID": .string(id.uuidString), "language": .string(effective), "files": .array(files)])
        }
        if method == "remotion.render" {
            return try await renderProject(project, language: effective, params: params, notify: notify)
        }
        let folder = try outputDirectory(params) ?? storage.remotionRenderDir(projectID: id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let frame = params["frame"]?.int ?? 0
        let output = folder.appendingPathComponent("frame-\(frame)-\(UUID().uuidString).png")
        let work = folder.appendingPathComponent(".export-" + UUID().uuidString, isDirectory: true)
        let temporary = work.appendingPathComponent(output.lastPathComponent)
        defer { try? fm.removeItem(at: work) }
        let inputs = try pinProject(project, language: effective, in: work)
        try await MotionSwiftEngine.renderStill(projectDir: inputs, frame: frame,
                                                width: project.compositionWidth, height: project.compositionHeight,
                                                fps: Double(project.compositionFps), to: temporary)
        try Task.checkCancellation()
        try fm.moveItem(at: temporary, to: output)
        return .object(["footageID": .string(id.uuidString), "language": .string(effective), "path": .string(output.path)])
    }

    /// Files may not compile yet. The document keeps a copy of Composition.tsx, so save both or neither.
    private func changeFiles(of project: RemotionProject, language: String, method: String, params: Parameters) throws -> JSONValue {
        func text(_ item: JSONValue, _ key: String) throws -> String {
            guard let value = item[key]?.string else { throw RPCError.invalidParams("Expected \(key) for each file.") }
            return value
        }
        try RemotionRuntime.scaffold(at: project.projectDir, includeComposition: false)
        let fm = FileManager.default
        let original = project.projectDir.appendingPathComponent(CompositionFiles.entry)
        if !fm.fileExists(atPath: original.path), !project.compositionSource.isEmpty {
            try RemotionCodeBuilder.writeComposition(project: project, source: project.compositionSource)
        }
        let root = try project.prepareTranslationDirectory(for: language)
        let composition = CompositionFiles(root: root)
        var deleted: [String] = []
        let files: [(path: String, source: String)]
        switch method {
        case "remotion.edit":
            files = [(CompositionFiles.entry, try text(.object(params), "source"))]
        case "remotion.writeFiles":
            files = try (params["files"]?.array ?? []).map { (try text($0, "path"), try text($0, "source")) }
            deleted = params["deletePaths"]?.array?.compactMap(\.string) ?? []
        default:
            files = try composition.edited((params["edits"]?.array ?? []).map {
                .init(path: try text($0, "path"), oldString: try text($0, "oldString"), newString: try text($0, "newString"))
            })
        }
        try composition.write(files, deleting: deleted) {
            let entry = root.appendingPathComponent(CompositionFiles.entry)
            let source = fm.fileExists(atPath: entry.path) ? try String(contentsOf: entry, encoding: .utf8) : ""
            // Also marks the composition as changed when only other files were, so previews refresh.
            project.upsertTranslation(languageCode: language, compositionSource: source)
            try context.save()
        }
        var result: Parameters = ["footageID": .string(project.id.uuidString), "language": .string(language)]
        if method == "remotion.edit" {
            result["path"] = .string(root.appendingPathComponent(CompositionFiles.entry).path)
        } else {
            result["paths"] = .array(files.map { .string($0.path) })
            result["deletedPaths"] = .array(deleted.map { .string($0) })
        }
        return .object(result)
    }

    private func pinProject(_ project: RemotionProject, language: String, in work: URL) throws -> URL {
        let fm = FileManager.default
        let inputs = work.appendingPathComponent("inputs", isDirectory: true)
        try fm.createDirectory(at: inputs, withIntermediateDirectories: true)
        for item in ["src", "tsconfig.json", "public"] {
            try Task.checkCancellation()
            let root = item == "public" ? project.projectDir : project.projectDir(for: language)
            try fm.copyItem(at: root.appendingPathComponent(item), to: inputs.appendingPathComponent(item))
        }
        return inputs
    }

    private func renderProject(_ project: RemotionProject, language: String, params: Parameters,
                               notify: @escaping Notify) async throws -> JSONValue {
        let width = params["width"]?.int ?? project.compositionWidth
        let height = params["height"]?.int ?? project.compositionHeight
        let fps = params["fps"]?.int ?? project.compositionFps
        let alpha = params["preserveAlpha"]?.bool ?? project.transparentBackground
        guard (2...16384).contains(width), (2...16384).contains(height), (1...240).contains(fps) else {
            throw RPCError.invalidParams("Invalid Remotion dimensions or frame rate.")
        }
        let id = project.id
        let duration = project.durationSeconds
        let progress = RenderProgressSink(id: id, revision: 0, footage: true, notify: notify)
        defer { progress.active = false }
        func result(_ row: RemotionRender, cached: Bool) -> JSONValue {
            progress.report(1)
            return .object(["renderID": .string(row.id.uuidString), "version": .int(row.versionNumber),
                            "path": .string(row.videoURL.path), "cached": .bool(cached)])
        }
        let hash = try RemotionRenderService.currentHash(project: project, width: width, height: height, fps: fps,
                                                         preserveAlpha: alpha, language: language)
        if params["force"]?.bool != true,
           let hit = RemotionRenderService.renders(for: project, context: context).first(where: {
               $0.languageCode == language && $0.sourceHash == hash && FileManager.default.isReadableFile(atPath: $0.videoURL.path)
           }) {
            return result(hit, cached: true)
        }
        let fm = FileManager.default
        let folder = storage.remotionRenderDir(projectID: id)
        let work = folder.appendingPathComponent(".export-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let ext = alpha ? "mov" : "mp4"
        let movie = work.appendingPathComponent("output." + ext)
        let inputs = try pinProject(project, language: language, in: work)
        progress.report(0)
        try await MotionSwiftMovieRenderer.render(.init(projectDir: inputs, output: movie, width: width, height: height,
                                                        fps: fps, preserveAlpha: alpha, captureScale: nil)) { update in
            guard let value = update.fraction else { return }
            Task { @MainActor in progress.report(value * 0.99) }
        }
        try Task.checkCancellation()
        let thumbnail = await VideoThumbnailer.generate(for: movie, storage: storage)
        var registered = false
        defer { if !registered, let thumbnail { storage.deleteFile(at: thumbnail) } }
        let info = await VideoThumbnailer.probe(url: movie)
        try Task.checkCancellation()
        guard let live = try context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first else {
            throw RPCError(-32020, "remotion.deleted")
        }
        let version = (RemotionRenderService.renders(for: live, context: context).first?.versionNumber ?? 0) + 1
        let filename = String(format: "v%03d-%@.%@", version, String(hash.suffix(8)), ext)
        let url = folder.appendingPathComponent(filename)
        guard let path = storage.relativePath(for: url) else { throw RPCError.invalidParams("Invalid render path.") }
        let row = RemotionRender(projectID: id, versionNumber: version, sourceHash: hash, width: info?.width ?? width,
                                 height: info?.height ?? height, fps: fps, filePath: path, thumbnailFilePath: thumbnail,
                                 durationSeconds: info?.duration ?? duration, languageCode: language)
        try fm.moveItem(at: movie, to: url)
        do {
            context.insert(row)
            live.updatedAt = Date()
            try context.save()
            registered = true
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
        return result(row, cached: false)
    }

    private func outputDirectory(_ params: Parameters) throws -> URL? {
        guard let value = params["outputDir"] else { return nil }
        guard let path = value.string, !path.isEmpty else { throw RPCError.invalidParams("Invalid outputDir.") }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        guard !directory.pathComponents.contains(where: { $0.lowercased().hasSuffix(".rxfilmstudio") }) else {
            throw RPCError.invalidParams("Choose an output directory outside a film, or omit outputDir to save a version.")
        }
        return directory
    }

    private func render(id: UUID, revision: Int, name: String, language: String, timeline: Timeline,
                        sources: MotionSequenceSources, params: Parameters, options: TimelineExporter.Options,
                        captions: PreparedRenderCaptions, notify: @escaping Notify) async throws -> JSONValue {
        let external = try outputDirectory(params)
        let folder = external ?? storage.sequenceRenderDir(sequenceID: id)
        let fm = FileManager.default
        let work = folder.appendingPathComponent(".export-\(UUID().uuidString)", isDirectory: true)
        let movie = work.appendingPathComponent("video." + options.fileExtension)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let progress = RenderProgressSink(id: id, revision: revision, notify: notify)
        defer { progress.active = false }
        progress.report(0)
        let pinned = try pin(sources, in: work)
        let prepared = await MotionSequenceEngine.probe(pinned, timeline: timeline, blenderRoot: work.appendingPathComponent("Blender"))
        let compiled = try await FilmMotionCompiler.compile(
            FilmMotionCompiler.localized(timeline, language: language), sources: prepared,
            options: MotionSequenceOptions(includeCaptions: options.burnsInCaptions,
                                           audio: options.audio == nil ? .none : .all, audioOnly: options.isAudioOnly)
        )
        do {
            try await MotionSequenceEngine.export(compiled, timeline: timeline, to: movie, options: options) { value in
                Task { @MainActor in progress.report(value * 0.99) }
            }
        } catch TimelineExportError.cancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()
        let finished = try await captions.embed(movie, options: options, timeline: timeline)
        let files = try await captions.files(delivery: options.captions)
        let info = external != nil || options.isAudioOnly ? nil : await VideoThumbnailer.probe(url: finished)
        let thumbnail = external != nil || options.isAudioOnly ? nil : await VideoThumbnailer.generate(for: finished, storage: storage)
        var committed = false
        var created: [URL] = []
        defer {
            if !committed {
                for file in created { try? fm.removeItem(at: file) }
                if let thumbnail { storage.deleteFile(at: thumbnail) }
            }
        }
        try Task.checkCancellation()
        // Allocate names at commit time. No suspension until the movie,
        // subtitle files and history row have been published together.
        var result: Parameters = ["sequenceID": .string(id.uuidString), "sequenceRevision": .int(revision),
                                  "language": .string(language)]
        var version = 0
        let url: URL
        if external != nil {
            let base = name.replacingOccurrences(of: "[/:]", with: "-", options: .regularExpression)
            let stem = base.isEmpty || base.hasPrefix(".") ? "Sequence" : base
            var candidate = folder.appendingPathComponent("\(stem).\(options.fileExtension)")
            var index = 1
            while fm.fileExists(atPath: candidate.path) {
                index += 1
                candidate = folder.appendingPathComponent("\(stem) \(index).\(options.fileExtension)")
            }
            url = candidate
        } else {
            let history = try context.fetch(FetchDescriptor<SequenceRender>(predicate: #Predicate { $0.sequenceID == id }))
            version = (history.map(\.versionNumber).max() ?? 0) + 1
            url = folder.appendingPathComponent(String(format: "v%03d.%@", version, options.fileExtension))
        }
        for suffix in files.keys.sorted() {
            let file = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + suffix)
            try files[suffix]?.write(to: file, options: .withoutOverwriting)
            created.append(file)
        }
        result["captionFiles"] = .array(created.map { .string($0.path) })
        let captionPaths = created.compactMap { storage.relativePath(for: $0) }
        try fm.moveItem(at: finished, to: url)
        created.append(url)
        result["path"] = .string(url.path)
        if external == nil {
            guard let sequence = try context.fetch(FetchDescriptor<SequenceProject>(predicate: #Predicate { $0.id == id })).first,
                  let relative = storage.relativePath(for: url) else { throw RPCError(-32020, "sequence.deleted") }
            let render = SequenceRender(sequenceID: id, versionNumber: version, filePath: relative, thumbnailFilePath: thumbnail,
                                        width: options.isAudioOnly ? 0 : info?.width ?? timeline.width,
                                        height: options.isAudioOnly ? 0 : info?.height ?? timeline.height,
                                        fps: options.isAudioOnly ? 0 : timeline.fps, durationSeconds: info?.duration ?? timeline.duration,
                                        preset: options.video?.rawValue ?? "audio", captionFilePaths: captionPaths, languageCode: language)
            context.insert(render)
            sequence.updatedAt = Date()
            try context.save()
            result["renderID"] = .string(render.id.uuidString)
            result["version"] = .int(version)
        }
        committed = true
        progress.report(1)
        return .object(result)
    }

    /// APFS supports copy-on-write clones for these same-volume copies. An
    /// external file or a volume without cloning may need a physical copy.
    private func pin(_ sources: MotionSequenceSources, in work: URL) throws -> MotionSequenceSources {
        var pinned = sources
        var copies: [URL: URL] = [:]
        let fm = FileManager.default
        let blenderRoot = storage.blenderRoot.standardizedFileURL.path + "/"
        for (key, media) in sources.media {
            try Task.checkCancellation()
            guard case let .file(url, duration, size) = media else { continue }
            if copies[url] == nil {
                let base = url.standardizedFileURL.path.hasPrefix(blenderRoot) ? work.appendingPathComponent("Blender") : work
                let folder = base.appendingPathComponent(UUID().uuidString)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = folder.appendingPathComponent(url.lastPathComponent)
                try fm.copyItem(at: url.resolvingSymlinksInPath(), to: copy)
                copies[url] = copy
            }
            if let copy = copies[url] {
                pinned.media[key] = .file(copy, naturalDuration: duration, naturalSize: size)
            }
        }
        for (key, nested) in sources.nested {
            try Task.checkCancellation()
            let copy = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.copyItem(at: nested.publicDirectory.resolvingSymlinksInPath(), to: copy)
            pinned.nested[key] = MotionNestedProject(publicDirectory: copy, files: nested.files)
        }
        return pinned
    }
}

@MainActor
private final class RenderProgressSink {
    let id: UUID
    let revision: Int
    let notify: MotionService.Notify
    let footage: Bool
    private var previous: Double = -1
    var active = true

    init(id: UUID, revision: Int, footage: Bool = false, notify: @escaping MotionService.Notify) {
        self.id = id
        self.revision = revision
        self.notify = notify
        self.footage = footage
    }

    func report(_ fraction: Double) {
        guard active, fraction > previous else { return }
        previous = fraction
        if footage {
            notify("render.progress", .object(["footageID": .string(id.uuidString), "fraction": .number(fraction)]))
            return
        }
        notify("render.progress", .object(["sequenceID": .string(id.uuidString), "sequenceRevision": .int(revision),
                                           "fraction": .number(fraction)]))
    }
}
