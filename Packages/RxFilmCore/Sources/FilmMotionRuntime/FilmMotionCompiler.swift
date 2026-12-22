import FilmCoreProtocol
import Foundation
import MotionCore
import MotionPortable
import MotionRender
import SkiaKit
import VideoEditorCore

/// Preview and export compile exactly the same generated project. Nested assets
/// use MotionSequenceComposer's per-source StaticFileRoot rather than a process
/// global public directory. Each player owns its processor registration token.
@MainActor
public enum FilmMotionCompiler {
    public struct Compiled: @unchecked Sendable {
        public let bundle: String
        public let composition: Composition
        public let film: MotionSequenceComposition
    }

    private static var installed = false
    private static let compiler = Compiler()

    /// Serialize compiler access while retaining the caller's cancellation
    /// state. Superseded previews waiting in the queue skip compilation.
    private actor Compiler {
        func bundle(for film: MotionSequenceComposition) throws -> String {
            try Task.checkCancellation()
            let output = try PortableCompiler().compile(files: film.files, entry: MotionSequenceComposition.entry)
            try Task.checkCancellation()
            return try GraphLinker.link(output)
        }
    }

    public static func installProcessor() {
        guard !installed else { return }
        installed = true
        MediaProcessing.processor = { image, request in
            MotionSequenceProcessor.process(image, key: request.key, time: request.time,
                                            pixelWidth: request.pixelWidth, pixelHeight: request.pixelHeight)
        }
    }

    public static func compile(_ timeline: Timeline, sources: MotionSequenceSources,
                               options: MotionSequenceOptions) async throws -> Compiled {
        try Task.checkCancellation()
        let film = try MotionSequenceComposer.compose(timeline, sources: sources, options: options)
        return try await compile(film)
    }

    public static func compile(_ film: MotionSequenceComposition) async throws -> Compiled {
        installProcessor()
        try Task.checkCancellation()
        let bundle = try await compiler.bundle(for: film)
        try Task.checkCancellation()
        let object: [String: Any] = ["id": MotionSequenceComposition.compositionID, "width": film.width, "height": film.height,
                                     "fps": film.fps, "durationInFrames": film.durationInFrames]
        let composition = try JSONDecoder().decode(Composition.self, from: JSONSerialization.data(withJSONObject: object))
        try composition.validate()
        return Compiled(bundle: bundle, composition: composition, film: film)
    }

    /// Apply the sequence language only to caption clips without an explicit
    /// selection. In particular a bilingual clip must retain both languages.
    public static func localized(_ timeline: Timeline, language: String) -> Timeline {
        guard !language.isEmpty else { return timeline }
        var copy = timeline
        for clip in copy.allClips where clip.source.kind == .captions && clip.captions.languages == [""] {
            try? TimelineEditor.update(&copy, clipID: clip.id) {
                $0.captions = CaptionOptions(languages: [language], stripsPunctuation: $0.captions.stripsPunctuation)
            }
        }
        return copy
    }
}
