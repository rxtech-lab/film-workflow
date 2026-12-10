import Foundation
import SwiftData

@MainActor
enum MusicGenerationService {
    @discardableResult
    static func generate(
        project: MusicProject,
        context: ModelContext,
        config: AppConfig,
        onUploadProgress: BackendMediaUpload.ProgressHandler? = nil
    ) async throws -> GeneratedMusic {
        guard project.referenceImagePaths.count <= MusicProject.maximumReferenceImages else {
            throw BackendError.badRequest(String(localized: "Remove reference images until four or fewer remain, then generate the track again."))
        }
        let basePrompt = PromptBuilder.build(from: project)
        let prompt = project.inputModeEnum == .prompt
            ? basePrompt + "\n\nAdditional instructions:\n" + project.promptText
            : basePrompt

        let storage = ProjectStorage.forContainer(context.container)
        try AIRoute.requireSubscription()
        var images: [BackendMediaUpload.Image] = []
        for path in project.referenceImagePaths {
            guard let image = VideoInputImage(relativePath: path, storage: storage) else { continue }
            images.append(try await BackendMediaUpload.image(
                image.data, mimeType: image.mimeType, onProgress: onUploadProgress
            ))
        }
        let response = try await BackendMusicClient.generate(
            prompt: prompt,
            images: images,
            responseMimeType: project.outputFormatEnum.requestMimeType
        )

        let ext: String
        switch response.mimeType {
        case "audio/wav": ext = "wav"
        case "audio/mp3", "audio/mpeg": ext = "mp3"
        default: ext = "wav"
        }

        let relativePath = try storage.saveAudio(response.audioData, extension: ext, kind: .music)
        let durationSeconds = await AudioProbe.durationSeconds(of: storage.absoluteURL(for: relativePath))
        let generated = GeneratedMusic(
            audioFilePath: relativePath,
            lyricsText: response.lyricsText,
            project: project
        )
        generated.durationSeconds = durationSeconds
        context.insert(generated)
        project.updatedAt = Date()
        return generated
    }
}
