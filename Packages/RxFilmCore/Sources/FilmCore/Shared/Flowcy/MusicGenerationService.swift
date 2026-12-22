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
        #if !FILM_CORE
        if let remote = RemoteGeneration(context) {
            let model = project.subscriptionModel.isEmpty ? config.subscriptionMusicModel : project.subscriptionModel
            return try await remote.take("generate.music", id: project.id, model: model,
                                         type: GeneratedMusic.self, key: \.id)
        }
        #endif
        let input = project.musicInput(defaultModel: config.subscriptionMusicModel)
        let responseMimeType = project.outputFormatEnum.requestMimeType
        guard input.imagePaths.count <= MusicProject.maximumReferenceImages else {
            throw BackendError.badRequest(String(localized: "Remove reference images until four or fewer remain, then generate the track again."))
        }
        let basePrompt = PromptBuilder.build(from: project)
        let prompt = project.inputModeEnum == .prompt
            ? basePrompt + "\n\nAdditional instructions:\n" + project.promptText
            : basePrompt

        let storage = ProjectStorage.forContainer(context.container)
        try AIRoute.requireSubscription()
        var images: [BackendMediaUpload.Image] = []
        for path in input.imagePaths where FlowcyRequest.musicJob == nil {
            guard let image = VideoInputImage(relativePath: path, storage: storage) else { continue }
            images.append(try await BackendMediaUpload.image(
                image.data, mimeType: image.mimeType, onProgress: onUploadProgress
            ))
        }
        var audioReference: BackendMediaUpload.Reference?
        if let path = input.audioPath, FlowcyRequest.musicJob == nil {
            let url = storage.absoluteURL(for: path)
            let audio = try await MusicReferenceAudio.read(url)
            audioReference = try await BackendMediaUpload.upload(
                audio.data, filename: url.lastPathComponent, mimeType: audio.mimeType, onProgress: onUploadProgress
            )
        }
        let response = try await BackendMusicClient.generate(.init(
            model: FlowcyRequest.model ?? input.model, audioReference: audioReference, prompt: prompt,
            responseMimeType: responseMimeType, images: images
        ))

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
        if let id = FlowcyRequest.takeID { generated.id = id }
        context.insert(generated)
        project.updatedAt = Date()
        return generated
    }
}

nonisolated struct MusicReferenceAudio: Sendable {
    let data: Data
    let mimeType: String

    private static let byteLimit = 12_000_000

    enum ValidationError: LocalizedError {
        case invalidFile, invalidDuration

        var errorDescription: String? {
            switch self {
            case .invalidFile: String(localized: "Choose an MP3 or WAV file up to 12 MB.")
            case .invalidDuration: String(localized: "Choose an instrumental clip between 3 and 300 seconds long.")
            }
        }
    }

    @concurrent
    static func read(_ url: URL) async throws -> Self {
        let mimeType: String
        switch url.pathExtension.lowercased() {
        case "mp3": mimeType = "audio/mpeg"
        case "wav": mimeType = "audio/wav"
        default: throw ValidationError.invalidFile
        }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...byteLimit).contains(size) else { throw ValidationError.invalidFile }
        let duration = await AudioProbe.durationSeconds(of: url)
        guard (3...300).contains(duration) else { throw ValidationError.invalidDuration }
        let data = try Data(contentsOf: url)
        guard (1...byteLimit).contains(data.count) else { throw ValidationError.invalidFile }
        return Self(data: data, mimeType: mimeType)
    }
}
