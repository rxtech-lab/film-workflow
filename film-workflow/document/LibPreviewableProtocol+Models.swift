import AppKit
import CoreImage
import CryptoKit
import Foundation
import VideoEditorCore

extension GeneratedMusic: LibPreviewableProtocol {}
extension AudioRecordingTake: LibPreviewableProtocol {}
extension GeneratedNarrative: LibPreviewableProtocol {}
extension GeneratedImage: LibPreviewableProtocol {}
extension GeneratedVideo: LibPreviewableProtocol {}
extension ImportedAsset: LibPreviewableProtocol {
    /// A 3D film previews its active language's render, like a translated Remotion clip.
    func makeLibPreviewSource() -> LibPreviewSource {
        let url = isBlender ? blenderPreviewURL : mediaURL
        if let draft = realityDraft, !canDrag, (try? draft.realityKit.validate()) != nil {
            let renderer = BlenderDraftRenderer(design: draft.realityKit)
            return LibPreviewSource(id: clipSource.id, revision: draft.revision.uuidString,
                                    duration: draft.realityKit.scene.duration, isTemporal: true, canScrub: true) { time, size in
                await renderer.image(at: time, maximumSize: size)
            }
        }
        if isBlender, url == nil, let draft = blenderDraftPreviewSource() {
            return draft
        }
        return .file(id: clipSource.id, kind: timelineKind, mediaURL: url,
                     thumbnailURL: thumbnailURL, duration: knownDuration)
    }
}

extension CaptionProject: LibPreviewableProtocol {
    func makeLibPreviewSource() -> LibPreviewSource {
        CaptionLibraryPreviewCache.shared.preview(for: self).source
    }

    var libraryPreviewCaptionCount: Int {
        CaptionLibraryPreviewCache.shared.preview(for: self).captionCount
    }

    func buildLibraryCaptionPreview() -> CaptionLibraryPreviewCache.Preview {
        let selection: CaptionTextSelection = displayedTranslationLanguage.isEmpty
            ? .original
            : .translation(displayedTranslationLanguage)
        let cues = DocumentMediaResolver.cues(for: self, text: selection)
        let style = captionStyle
        let duration = max(storedDuration ?? 0, cues.map(\.end).max() ?? 0)
        let revision = "\(activeVersionID?.uuidString ?? "legacy"):\(displayedTranslationLanguage):\(cues.hashValue):\(style.hashValue):\(duration)"
        let source = LibPreviewSource(id: clipSource.id, revision: revision, duration: duration,
                                isTemporal: true, canScrub: duration > 0) { time, size in
            let text = cues.filter { $0.start <= time && time < $0.end }.map(\.text).joined(separator: "\n")
            let context = CGContext(data: nil, width: max(1, Int(size.width)), height: max(1, Int(size.height)),
                                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.setFillColor(NSColor.black.cgColor)
            context?.fill(CGRect(origin: .zero, size: size))
            if !text.isEmpty, let raster = TextRenderer.shared.image(for: text, style: style, frameSize: size),
               let image = LibraryCaptionRaster.context.createCGImage(raster, from: CGRect(origin: .zero, size: size)) {
                context?.draw(image, in: CGRect(origin: .zero, size: size))
            }
            return context?.makeImage()
        }
        return .init(source: source, captionCount: activeSegmentCount, cues: cues)
    }
}

@MainActor
private enum LibraryCaptionRaster { static let context = CIContext() }

extension RemotionProject: LibPreviewableProtocol {
    func makeLibPreviewSource() -> LibPreviewSource {
        makeLibPreviewSource(language: activeLanguage)
    }

    func makeLibPreviewSource(language: String) -> LibPreviewSource {
        let resolvedLang = effectiveLanguage(language)
        if !resolvedLang.isEmpty {
            _ = try? prepareTranslationDirectory(for: resolvedLang)
        }
        let directory = projectDir(for: resolvedLang)
        let source = compositionSource(for: resolvedLang)
        let width = compositionWidth, height = compositionHeight, fps = max(1, compositionFps)
        let duration = durationSeconds, name = name
        let modified = try? directory.appendingPathComponent("src/Composition.tsx").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let revision = "\(resolvedLang):\(updatedAt.timeIntervalSinceReferenceDate):\(source.hashValue):\(modified?.timeIntervalSinceReferenceDate ?? 0):\(width):\(height):\(fps)"
        let exists = !source.isEmpty || FileManager.default.fileExists(atPath: directory.appendingPathComponent("src/Composition.tsx").path)
        return LibPreviewSource(id: clipSource.id, revision: revision, duration: duration,
                                isTemporal: true, canScrub: exists && duration > 0) { time, size in
            guard exists else { return nil }
            return await LibraryRemotionThumbnails.image(title: name, directory: directory, source: source, time: time,
                                                         width: width, height: height, fps: fps, size: size)
        }
    }
}

/// Builds a temporal `LibPreviewSource` for a sequence by compositing its
/// active clips at each sampled timestamp, reusing every clip's cached preview.
@MainActor
enum SequenceLibraryPreview {
    struct Built {
        let source: LibPreviewSource
        let duration: TimeInterval
        let remotionDirectories: Set<URL>
    }

    private enum VisualContent: Sendable {
        case media(LibPreviewSource)
        case captions(cues: [TextCue], style: TextStyle, options: CaptionOptions)
        case cursor(RecordingClipPresentation)
    }

    private struct VisualLayer: Sendable {
        let clip: Clip
        let content: VisualContent
    }

    private struct AudioLayer: Sendable {
        let clip: Clip
        let source: LibPreviewSource
    }

    /// Without a `language`, in the one the sequence is set to.
    static func build(for sequence: SequenceProject, language: String? = nil, index: LibraryIndex) -> Built? {
        build(timeline: sequence.timeline, id: "sequence:\(sequence.id.uuidString)",
              revision: sequence.timelineData.hashValue, language: language ?? sequence.activeLanguage, index: index)
    }

    static func build(for preview: StoryboardLibraryPreview, index: LibraryIndex) -> Built? {
        build(timeline: preview.timeline, id: "storyboard:\(preview.timeline.id.uuidString)",
              revision: preview.hashValue, language: "", index: index, slates: preview.slates)
    }

    private static func build(timeline: Timeline, id: String, revision: Int, language: String,
                              index: LibraryIndex, slates: [String: [TextCue]] = [:]) -> Built? {
        let duration = timeline.duration
        guard duration.isFinite, duration > 0 else { return nil }

        let effectiveTimeline = SequenceCaptionSources.timeline(timeline, applyingSequenceLanguage: language)

        var visualLayers: [VisualLayer] = []
        var audioLayers: [AudioLayer] = []
        var remotionDirectories: Set<URL> = []
        var revisionParts: [String: String] = [:]
        var mediaCache: [String: (LibPreviewSource, URL?)] = [:]

        // Resolve picture tracks back-to-front so compositing order matches the viewer.
        for track in effectiveTimeline.pictureTracksBackToFront where track.isEnabled {
            for clip in track.renderedClips where clip.opacity > 0 {
                if let cues = slates[clip.source.id] {
                    let content = VisualContent.captions(cues: cues, style: clip.text ?? .caption, options: clip.captions)
                    visualLayers.append(VisualLayer(clip: clip, content: content))
                    continue
                }
                guard let (content, rev, remotionDir) = resolveVisual(
                    clip: clip, language: language, index: index, mediaCache: &mediaCache
                ) else { continue }
                visualLayers.append(VisualLayer(clip: clip, content: content))
                revisionParts[clip.source.id] = rev
                if let remotionDir { remotionDirectories.insert(remotionDir) }
            }
        }

        // Resolve audio tracks for fallback waveform thumbnails when a timestamp has no visual clip.
        var audioCache: [String: LibPreviewSource] = [:]
        for track in effectiveTimeline.tracks where track.kind == .audio && track.isEnabled {
            for clip in track.renderedClips {
                let audioSource: LibPreviewSource?
                if let cached = audioCache[clip.source.id] {
                    audioSource = cached
                } else if let resolved = resolveAudio(clip: clip, language: language, index: index) {
                    audioCache[clip.source.id] = resolved
                    audioSource = resolved
                } else {
                    audioSource = nil
                }
                guard let audioSource else { continue }
                audioLayers.append(AudioLayer(clip: clip, source: audioSource))
                if revisionParts[clip.source.id] == nil {
                    revisionParts[clip.source.id] = audioSource.revision
                }
            }
        }

        let sortedSourceRevs = revisionParts.keys.sorted().map { "\($0)=\(revisionParts[$0] ?? "")" }.joined(separator: ";")
        let revision = "\(language)|\(revision)|\(timeline.width)x\(timeline.height)|\(timeline.backgroundHex)|\(sortedSourceRevs)"
        let width = max(1, timeline.width)
        let height = max(1, timeline.height)
        let backgroundHex = timeline.backgroundHex

        let source = LibPreviewSource(
            id: id,
            revision: revision,
            duration: duration,
            isTemporal: true,
            canScrub: true
        ) { time, size in
            await renderFrame(
                at: time,
                maximumSize: size,
                timelineWidth: width,
                timelineHeight: height,
                backgroundHex: backgroundHex,
                visualLayers: visualLayers,
                audioLayers: audioLayers
            )
        }
        return Built(source: source, duration: duration, remotionDirectories: remotionDirectories)
    }

    private static func resolveVisual(
        clip: Clip,
        language: String,
        index: LibraryIndex,
        mediaCache: inout [String: (LibPreviewSource, URL?)]
    ) -> (VisualContent, String, URL?)? {
        if let cached = mediaCache[clip.source.id] {
            return (.media(cached.0), cached.0.revision, cached.1)
        }
        guard let (prefix, uuid) = DocumentMediaResolver.parse(clip.source.id) else { return nil }
        switch prefix {
        case .video:
            guard let file = index.videos.flatMap(\.generatedFiles).first(where: { $0.id == uuid }) else { return nil }
            let src = file.makeLibPreviewSource()
            mediaCache[clip.source.id] = (src, nil)
            return (.media(src), src.revision, nil)
        case .image:
            guard let file = index.images.flatMap(\.generatedFiles).first(where: { $0.id == uuid }) else { return nil }
            let src = file.makeLibPreviewSource()
            mediaCache[clip.source.id] = (src, nil)
            return (.media(src), src.revision, nil)
        case .imported:
            guard let asset = index.imported(uuid) else { return nil }
            let src = asset.makeLibPreviewSource()
            mediaCache[clip.source.id] = (src, nil)
            return (.media(src), src.revision, nil)
        case .remotion:
            guard let project = index.remotion(uuid) else { return nil }
            let src = project.makeLibPreviewSource(language: language)
            let dir = project.projectDir(for: language).standardizedFileURL
            mediaCache[clip.source.id] = (src, dir)
            return (.media(src), src.revision, dir)
        case .caption:
            guard let project = index.caption(uuid) else { return nil }
            let cached = CaptionLibraryPreviewCache.shared.preview(for: project)
            let cues: [TextCue]
            if project.displayedTranslationLanguage.isEmpty {
                cues = cached.cues
            } else {
                cues = cached.cues.map {
                    TextCue(start: $0.start, end: $0.end, text: $0.translations[""] ?? $0.text, translations: $0.translations)
                }
            }
            let style = clip.text ?? project.captionStyle
            return (.captions(cues: cues, style: style, options: clip.captions),
                    "\(cached.source.revision):\(style.hashValue):\(clip.captions.hashValue)", nil)
        case .screenRecording:
            let takes = index.recordings.flatMap(\.takes)
            if let take = takes.first(where: { $0.id == uuid }) {
                let src = take.makeLibPreviewSource()
                return (.media(src), src.revision, nil)
            }
            for take in takes {
                guard let component = take.components.first(where: { $0.id == uuid }) else { continue }
                switch component.role {
                case .shortcuts:
                    let style = clip.text ?? take.project?.shortcutStyle ?? .caption
                    let cues = clip.recordingShortcuts ?? component.cues
                    return (.captions(cues: cues, style: style, options: .transcript),
                            "\(cues.hashValue):\(style.hashValue)", nil)
                case .cursor:
                    guard var presentation = clip.recording ?? component.presentation else { return nil }
                    presentation.cursorSize = max(presentation.cursorSize, 0.12)
                    return (.cursor(presentation), "\(presentation.pointer.count):\(presentation.hashValue)", nil)
                default:
                    let src = component.makeLibPreviewSource(take: take, storage: ProjectStorage.for(model: take))
                    return (.media(src), src.revision, nil)
                }
            }
            return nil
        case .music, .narration, .recordingZoom, .audioRecording:
            return nil
        }
    }

    private static func resolveAudio(clip: Clip, language: String, index: LibraryIndex) -> LibPreviewSource? {
        guard let (prefix, uuid) = DocumentMediaResolver.parse(clip.source.id) else { return nil }
        switch prefix {
        case .music:
            return index.music.flatMap(\.generatedFiles).first(where: { $0.id == uuid })?.makeLibPreviewSource()
        case .audioRecording:
            return index.audioRecordings.flatMap(\.takes).first(where: { $0.id == uuid })?.makeLibPreviewSource()
        case .narration:
            guard let take = index.narrations.flatMap(\.generatedFiles).first(where: { $0.id == uuid }) else { return nil }
            if !language.isEmpty,
               let translated = take.project?.latestGeneratedFile(for: language),
               FileManager.default.fileExists(atPath: translated.audioURL.path) {
                return translated.makeLibPreviewSource()
            }
            return take.makeLibPreviewSource()
        case .imported:
            return index.imported(uuid)?.makeLibPreviewSource()
        case .screenRecording:
            for take in index.recordings.flatMap(\.takes) {
                if let component = take.components.first(where: { $0.id == uuid }) {
                    return component.makeLibPreviewSource(take: take, storage: ProjectStorage.for(model: take))
                }
            }
            return nil
        case .video:
            return index.videos.flatMap(\.generatedFiles).first(where: { $0.id == uuid })?.makeLibPreviewSource()
        case .remotion, .image, .caption, .recordingZoom:
            return nil
        }
    }

    private static func renderFrame(
        at time: TimeInterval,
        maximumSize size: CGSize,
        timelineWidth: Int,
        timelineHeight: Int,
        backgroundHex: String,
        visualLayers: [VisualLayer],
        audioLayers: [AudioLayer]
    ) async -> CGImage? {
        let activeVisual = visualLayers.filter { $0.clip.start <= time && time < $0.clip.end }
        if activeVisual.isEmpty {
            if let audio = audioLayers.first(where: { $0.clip.start <= time && time < $0.clip.end }) {
                return await audio.source.thumbnail(at: audio.clip.sourceTime(at: time), maximumSize: size)
            }
            return solidBackground(hex: backgroundHex, size: size)
        }

        let scale = min(1, max(size.width / Double(timelineWidth), size.height / Double(timelineHeight)))
        let canvasWidth = max(1, Int((Double(timelineWidth) * scale).rounded()))
        let canvasHeight = max(1, Int((Double(timelineHeight) * scale).rounded()))
        let canvas = CGSize(width: canvasWidth, height: canvasHeight)

        // Fetch any async thumbnails before opening the CGContext so cancellation can exit cleanly.
        var resolvedImages: [CGImage?] = []
        resolvedImages.reserveCapacity(activeVisual.count)
        for layer in activeVisual {
            guard !Task.isCancelled else { return nil }
            let clipTime = layer.clip.sourceTime(at: time)
            switch layer.content {
            case .media(let mediaSource):
                resolvedImages.append(await mediaSource.thumbnail(at: clipTime, maximumSize: canvas))
            case .captions(let cues, let style, let options):
                let text = cues
                    .filter { $0.start <= clipTime && clipTime < $0.end }
                    .map { options.text(for: $0) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                if !text.isEmpty,
                   let raster = TextRenderer.shared.image(for: text, style: style, frameSize: canvas),
                   let image = LibraryCaptionRaster.context.createCGImage(raster, from: CGRect(origin: .zero, size: canvas)) {
                    resolvedImages.append(image)
                } else {
                    resolvedImages.append(nil)
                }
            case .cursor(let presentation):
                if let raster = RecordingRenderer.cursor(presentation, time: clipTime + presentation.timeOffset, size: canvas),
                   let image = LibraryCaptionRaster.context.createCGImage(raster, from: CGRect(origin: .zero, size: canvas)) {
                    resolvedImages.append(image)
                } else {
                    resolvedImages.append(nil)
                }
            }
        }
        guard !Task.isCancelled else { return nil }

        guard let context = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.setFillColor(PreviewGeometry.color(backgroundHex))
        context.fill(CGRect(origin: .zero, size: canvas))

        for (layer, image) in zip(activeVisual, resolvedImages) {
            guard let image else { continue }
            let alpha = CGFloat(min(1, max(0, layer.clip.opacity)))
            guard alpha > 0 else { continue }
            context.saveGState()
            context.setAlpha(alpha)
            switch layer.content {
            case .media:
                let placed = PreviewGeometry.placement(
                    source: CGSize(width: image.width, height: image.height),
                    canvas: canvas,
                    transform: layer.clip.transform
                )
                context.draw(image, in: placed)
            case .captions, .cursor:
                context.draw(image, in: CGRect(origin: .zero, size: canvas))
            }
            context.restoreGState()
        }
        return context.makeImage()
    }

    private static func solidBackground(hex: String, size: CGSize) -> CGImage? {
        let width = max(1, Int(size.width.rounded()))
        let height = max(1, Int(size.height.rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(PreviewGeometry.color(hex))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

/// Only one background native capture at a time, regardless of how many
/// library/timeline tiles become visible. The viewer retains its own live session.
@MainActor
private enum LibraryRemotionThumbnails {
    // Compiled projects are cached by MotionSwiftEngine, so consecutive frames of
    // one composition reuse the same bundle without a long-lived session.
    static var tail: Task<Void, Never>?

    static func image(title: String, directory: URL, source: String, time: Double, width: Int, height: Int, fps: Int, size: CGSize) async -> CGImage? {
        let previous = tail
        let work = Task { @MainActor () -> CGImage? in
            await previous?.value
            guard !Task.isCancelled else { return nil }
            do {
                try RemotionRuntime.shared.prepareProjectDirectory(directory)
                let sourceURL = directory.appendingPathComponent("src/Composition.tsx")
                if !FileManager.default.fileExists(atPath: sourceURL.path), !source.isEmpty {
                    try source.write(to: sourceURL, atomically: true, encoding: .utf8)
                }
                let hash = try await Task.detached(priority: .utility) {
                    try RemotionSourceHasher.hash(projectDir: directory, width: width, height: height, fps: fps)
                }.value
                try Task.checkCancellation()
                let frame = max(0, Int((time * Double(fps)).rounded(.down)))
                let scale = min(1, max(size.width / Double(max(1, width)), size.height / Double(max(1, height))))
                let key = SHA256.hash(data: Data("\(directory.path):\(hash):\(frame):\(scale):\(MotionSwiftEngine.fingerprint)".utf8))
                    .map { String(format: "%02x", $0) }.joined()
                let output = RenderDiskCache.url(.remotionFrames, key: key, extension: "png")
                if !FileManager.default.fileExists(atPath: output.path) {
                    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try await RenderQueue.shared.run(.thumbnail, title: title) { @MainActor _ in
                        try await MotionSwiftEngine.renderStill(projectDir: directory, frame: frame, width: width, height: height,
                                                                fps: Double(fps), scale: scale, to: output)
                    }
                }
                return NSImage(contentsOf: output)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            } catch { return nil }
        }
        tail = Task { _ = await work.value }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}
