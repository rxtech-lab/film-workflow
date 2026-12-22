import AVFoundation
import Foundation
import SwiftData
import VideoEditorCore

/// Everything read from SwiftData is captured with the same timeline revision
/// as the picture. No edit can change a subtitle track halfway through export.
@MainActor
struct PreparedRenderCaptions {
    let tracks: [CaptionTrack]
    let style: TextStyle
    let sidecar: CaptionTranscriptSnapshot?
    let request: CaptionRenderRequest

    init(sequence: SequenceProject, context: ModelContext, options: TimelineExporter.Options,
         request: CaptionRenderRequest) {
        self.request = request
        style = SequenceCaptionSources.effectiveStyle(in: sequence)
        tracks = options.captions == .embedded
            ? SequenceCaptionSources.preparedTracks(in: sequence, context: context, languages: request.trackLanguages)
                .filter { !$0.cues.isEmpty }
            : []
        sidecar = request.writesFiles(for: options.captions)
            ? SequenceCaptionSources.sidecarSnapshot(in: sequence, context: context)
            : nil
    }

    func embed(_ movie: URL, options: TimelineExporter.Options, timeline: Timeline) async throws -> URL {
        guard !tracks.isEmpty else { return movie }
        let url = movie.deletingLastPathComponent().appendingPathComponent("subtitled." + movie.pathExtension)
        try await SubtitleTrackMuxer.mux(movie: movie, tracks: tracks, style: style,
                                        frameSize: options.outputSize(for: timeline.size) ?? timeline.size,
                                        duration: CMTime(seconds: timeline.duration, preferredTimescale: 600),
                                        fileType: options.container.fileType, to: url)
        return url
    }

    func files(delivery: TimelineExporter.CaptionDelivery) async throws -> [String: Data] {
        guard let sidecar else { return [:] }
        var files: [String: Data] = [:]
        for language in request.fileLanguages(for: delivery) {
            try Task.checkCancellation()
            let options = CaptionExportOptions(
                format: request.sidecarFormat, granularity: .sentence, speakerStyle: .none,
                translationMode: language.isEmpty ? .originalOnly : .translationOnly, translationLanguage: language
            )
            let suffix = SequenceCaptionSources.sidecarFilename(movieStem: "", languageCode: language,
                sourceLanguage: sidecar.sourceLanguage, format: request.sidecarFormat)
            do {
                files[suffix] = try await CaptionExporter.render(sidecar, options: options)
            } catch CaptionExportError.noTranslation {
                continue
            }
        }
        return files
    }
}
