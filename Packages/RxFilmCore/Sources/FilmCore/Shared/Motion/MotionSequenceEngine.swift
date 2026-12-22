import FilmMotionRuntime
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import MotionCore
import MotionPortable
import MotionRender
import SkiaKit
import SwiftData
import VideoEditorCore

/// Sequences rendered by MotionSwift: the timeline becomes a generated Remotion-style film
/// (`MotionSequenceComposer`) whose video, image and audio clips are native MotionSwift media,
/// Remotion clips nested compositions, and Core Image work a host processor. Preview and export
/// share it, so Remotion clips no longer need rendering to movie files first.
@MainActor
enum MotionSequenceEngine {
    typealias Compiled = FilmMotionCompiler.Compiled

    static func installProcessor() { FilmMotionCompiler.installProcessor() }

    /// Whether the viewer has anything to draw for this timeline. Every timeline renders
    /// through MotionSwift; there is no AVFoundation compositor fallback.
    static func previews(_ timeline: Timeline) -> Bool {
        !timeline.isEmpty
    }

    // MARK: Sources

    /// Resolves every clip the film reads. Remotion clips become nested projects read from
    /// disk; everything else goes through the document resolver.
    static func sources(for timeline: Timeline, document: ProjectDocument, resolver: any MediaResolver, language: String = "") async -> MotionSequenceSources {
        let sources = await resolvedSources(for: timeline, document: document, resolver: resolver, language: language)
        return await probe(sources, timeline: timeline, blenderRoot: document.storage.blenderRoot)
    }

    /// With the document resolver, capture *all* model-dependent values in
    /// one actor turn. The media probes below can then suspend independently.
    static func resolvedSources(for timeline: Timeline, document: ProjectDocument,
                                resolver: any MediaResolver, language: String) async -> MotionSequenceSources {
        var sources = MotionSequenceSources()
        let context = document.container.mainContext
        var seen = Set<String>()
        for clip in timeline.renderedClips where seen.insert(clip.source.id).inserted {
            if clip.source.kind == .remotion {
                guard let (prefix, id) = DocumentMediaResolver.parse(clip.source.id), prefix == .remotion,
                      let project = try? context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first,
                      let nested = try? nestedProject(project, language: language) else {
                    sources.failures[clip.source.id] = .missing(clip.source)
                    continue
                }
                sources.nested[clip.source.id] = nested
                continue
            }
            do {
                let media: ResolvedMedia
                if let documentResolver = resolver as? DocumentMediaResolver {
                    media = try documentResolver.resolveOnMain(clip.source)
                } else {
                    media = try await resolver.resolve(clip.source)
                }
                if let url = media.fileURL, !FileManager.default.isReadableFile(atPath: url.path) {
                    throw MediaResolverError.missing(clip.source)
                }
                sources.media[clip.source.id] = media
            } catch let error as MediaResolverError {
                sources.failures[clip.source.id] = error
            } catch {
                sources.failures[clip.source.id] = .missing(clip.source)
            }
        }
        return sources
    }

    @concurrent
    static func probe(_ captured: MotionSequenceSources, timeline: Timeline, blenderRoot: URL) async -> MotionSequenceSources {
        var sources = captured
        // Probe sizes and durations off the main actor.
        var seen = Set<URL>()
        let reversedFiles = Set(timeline.renderedClips.filter(\.isReversed).compactMap { sources.media[$0.source.id]?.fileURL })
        let blenderRoot = blenderRoot.standardizedFileURL.path + "/"
        for clip in timeline.renderedClips {
            if Task.isCancelled { break }
            guard let url = sources.media[clip.source.id]?.fileURL, seen.insert(url).inserted else { continue }
            // Read the clock from the pinned movie, even if the linked scene
            // has been re-rendered since this export began.
            let blender = url.standardizedFileURL.path.hasPrefix(blenderRoot)
            if !blender, reversedFiles.contains(url) {
                sources.reversedAudio[url] = try? await ReversedAudioCache.shared.file(for: url)
            }
            if clip.source.kind == .image {
                sources.naturalSizes[url] = imageSize(url)
            } else {
                let (size, duration, step) = await videoInfo(url, readFrameDuration: blender)
                if let step, step.isFinite, step > 0 { sources.imageSequenceFrameDurations[url] = step }
                if let size { sources.naturalSizes[url] = size }
                if let duration { sources.durations[url] = duration }
            }
        }
        return sources
    }

    /// A Remotion project's `src/` sources for `language` (falling back to original), scaffolded if needed.
    static func nestedProject(_ project: RemotionProject, language: String = "") throws -> MotionNestedProject {
        let effective = project.effectiveLanguage(language)
        if !effective.isEmpty {
            let needsSeed = !FileManager.default.fileExists(atPath: project.translationDir(for: effective)
                .appendingPathComponent("src/Composition.tsx").path)
            let langDir = try project.prepareTranslationDirectory(for: effective).standardizedFileURL
            let source = langDir.appendingPathComponent("src/Composition.tsx")
            let variantSource = project.compositionSource(for: effective)
            if needsSeed, !variantSource.isEmpty {
                try variantSource.write(to: source, atomically: true, encoding: .utf8)
            }
            let files = try PortableCompiler.sources(in: langDir).filter { $0.key.hasPrefix("src/") }
            let publicDir = project.projectDir.standardizedFileURL.appendingPathComponent("public", isDirectory: true)
            return MotionNestedProject(publicDirectory: publicDir, files: files)
        }
        let directory = project.projectDir.standardizedFileURL
        try RemotionRuntime.scaffold(at: directory, includeComposition: false)
        let source = directory.appendingPathComponent("src/Composition.tsx")
        if !FileManager.default.fileExists(atPath: source.path), !project.compositionSource.isEmpty {
            try RemotionCodeBuilder.writeComposition(project: project, source: project.compositionSource)
        }
        return try nestedProject(at: directory)
    }

    /// The `src/` sources of the project folder at `directory`.
    nonisolated static func nestedProject(at directory: URL) throws -> MotionNestedProject {
        let directory = directory.standardizedFileURL
        let files = try PortableCompiler.sources(in: directory).filter { $0.key.hasPrefix("src/") }
        return MotionNestedProject(publicDirectory: directory.appendingPathComponent("public", isDirectory: true), files: files)
    }

    nonisolated static func imageSize(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// Oriented size, as MotionSwift decodes with the preferred transform applied.
    nonisolated static func videoInfo(_ url: URL, readFrameDuration: Bool = false) async -> (CGSize?, TimeInterval?, TimeInterval?) {
        let asset = AVURLAsset(url: url)
        let duration = try? await CMTimeGetSeconds(asset.load(.duration))
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else {
            return (nil, duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, nil)
        }
        let oriented = CGRect(origin: .zero, size: natural).applying(transform).size
        let step = readFrameDuration ? try? await track.load(.minFrameDuration).seconds : nil
        return (CGSize(width: abs(oriented.width), height: abs(oriented.height)), duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, step)
    }

    // MARK: Compile

    /// Composes and compiles a film. Compilation runs the portable compiler off the main actor.
    static func compile(_ timeline: Timeline, document: ProjectDocument, resolver: any MediaResolver,
                        options: MotionSequenceOptions, language: String = "") async throws -> Compiled {
        installProcessor()
        let effectiveTimeline = FilmMotionCompiler.localized(timeline, language: language)
        let sources = await sources(for: effectiveTimeline, document: document, resolver: resolver, language: language)
        return try await FilmMotionCompiler.compile(effectiveTimeline, sources: sources, options: options)
    }

    static func compile(_ film: MotionSequenceComposition) async throws -> Compiled {
        try await FilmMotionCompiler.compile(film)
    }

    // MARK: Export

    /// Writes `timeline` to `url` with MotionSwift. Captions follow `options.captions`;
    /// cancelling the task removes the partial file.
    static func export(_ timeline: Timeline, document: ProjectDocument, resolver: any MediaResolver, to url: URL,
                       options: TimelineExporter.Options, language: String = "", progress: @escaping @Sendable (Double) -> Void) async throws {
        let options = options.normalized
        guard options.video != nil || options.audio != nil else { throw TimelineExportError.nothingToExport }
        let compiled = try await compile(timeline, document: document, resolver: resolver, options: MotionSequenceOptions(
            includeCaptions: options.burnsInCaptions, audio: options.audio == nil ? .none : .all,
            allowPlaceholders: false, audioOnly: options.isAudioOnly), language: language)
        try await export(compiled, timeline: timeline, to: url, options: options, progress: progress)
    }
}
