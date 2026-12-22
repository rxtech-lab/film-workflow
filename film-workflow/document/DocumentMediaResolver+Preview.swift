import AppKit
import SwiftData
import VideoEditorCore

extension DocumentMediaResolver {
    func thumbnail(for source: ClipSource, at time: TimeInterval) async -> CGImage? {
        if let preview = await libraryPreview(for: source) {
            return await preview.thumbnail(at: time, maximumSize: CGSize(width: 240, height: 136))
        }
        guard let media = try? await resolve(source), let url = media.fileURL else { return nil }
        switch source.kind {
        case .image:
            return NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        case .video, .remotion:
            return await VideoFrameThumbnails.image(url: url, time: time, maximumSize: CGSize(width: 240, height: 240))
        default:
            return nil
        }
    }

    @MainActor
    func libraryPreview(for source: ClipSource) async -> LibPreviewSource? {
        guard let (prefix, uuid) = Self.parse(source.id) else { return nil }
        let context = container.mainContext
        let model: (any LibPreviewableProtocol)?
        switch prefix {
        case .recordingZoom: return nil
        case .screenRecording:
            guard let (take, component) = try? RecordingTimelineService.resolve(id: uuid, context: context) else { return nil }
            // The library row asks with the take's own id and wants the
            // composite; a clip asks with its component's and wants only that.
            if take.id == uuid { return take.makeLibPreviewSource() }
            return component.makeLibPreviewSource(take: take, storage: storage)
        case .audioRecording:
            model = try? context.fetch(FetchDescriptor<AudioRecordingTake>(predicate: #Predicate { $0.id == uuid })).first
        case .music: model = try? context.fetch(FetchDescriptor<GeneratedMusic>(predicate: #Predicate { $0.id == uuid })).first
        case .narration: model = try? context.fetch(FetchDescriptor<GeneratedNarrative>(predicate: #Predicate { $0.id == uuid })).first
        case .image: model = try? context.fetch(FetchDescriptor<GeneratedImage>(predicate: #Predicate { $0.id == uuid })).first
        case .video: model = try? context.fetch(FetchDescriptor<GeneratedVideo>(predicate: #Predicate { $0.id == uuid })).first
        case .imported: model = try? context.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == uuid })).first
        case .caption: model = try? context.fetch(FetchDescriptor<CaptionProject>(predicate: #Predicate { $0.projectUUID == uuid })).first
        case .remotion: model = try? context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == uuid })).first
        }
        return model?.makeLibPreviewSource()
    }
}
