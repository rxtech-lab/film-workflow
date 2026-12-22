import FilmCoreProtocol
import Foundation
import VideoEditorCore

extension MotionSequenceSources {
    public func manifest(for timeline: Timeline) -> [String: PreviewSource] {
        var result: [String: PreviewSource] = [:]
        for clip in timeline.renderedClips where result[clip.source.id] == nil {
            let key = clip.source.id
            var value = PreviewSource(kind: clip.source.kind.rawValue)
            if let error = failures[key] {
                switch error {
                case .missing: value.failure = .missing
                case .unrendered: value.failure = .unrendered
                }
            } else if let project = nested[key] {
                value.files = project.files
                value.publicDirectory = project.publicDirectory.path
            } else if case let .file(url, duration, size) = media[key] {
                value.path = url.path
                if let dimensions = naturalSizes[url] ?? size {
                    value.width = Double(dimensions.width)
                    value.height = Double(dimensions.height)
                }
                value.duration = durations[url] ?? duration
                value.frameDuration = imageSequenceFrameDurations[url]
                value.reversedAudioPath = reversedAudio[url]?.path
            } else if case let .captions(cues) = media[key] {
                value.cues = cues.map { .init(start: $0.start, end: $0.end, text: $0.text, translations: $0.translations) }
            } else {
                value.failure = .missing
            }
            result[key] = value
        }
        return result
    }

    public init(manifest: [String: PreviewSource], timeline: Timeline) {
        self.init()
        var seen: Set<String> = []
        for clip in timeline.renderedClips where seen.insert(clip.source.id).inserted {
            let key = clip.source.id
            guard let value = manifest[key], value.failure == nil, value.kind == clip.source.kind.rawValue else {
                failures[key] = manifest[key]?.failure == .unrendered ? .unrendered(clip.source) : .missing(clip.source)
                continue
            }
            if let files = value.files, let directory = value.publicDirectory {
                nested[key] = MotionNestedProject(publicDirectory: URL(fileURLWithPath: directory, isDirectory: true), files: files)
            } else if let path = value.path {
                let url = URL(fileURLWithPath: path)
                if let width = value.width, let height = value.height {
                    naturalSizes[url] = CGSize(width: width, height: height)
                }
                durations[url] = value.duration
                imageSequenceFrameDurations[url] = value.frameDuration
                if let reversed = value.reversedAudioPath { reversedAudio[url] = URL(fileURLWithPath: reversed) }
                media[key] = .file(url, naturalDuration: value.duration, naturalSize: naturalSizes[url])
            } else if let cues = value.cues {
                media[key] = .captions(cues.map { TextCue(start: $0.start, end: $0.end, text: $0.text, translations: $0.translations) })
            } else {
                failures[key] = .missing(clip.source)
            }
        }
    }
}

public extension SequencePreviewSnapshot {
    func decodedTimeline() throws -> Timeline { try timeline.decode(Timeline.self) }

    @MainActor
    func compilePreview() async throws -> FilmMotionCompiler.Compiled {
        let timeline = try decodedTimeline()
        return try await FilmMotionCompiler.compile(FilmMotionCompiler.localized(timeline, language: language),
                                                    sources: MotionSequenceSources(manifest: sources, timeline: timeline),
                                                    options: .preview)
    }
}
