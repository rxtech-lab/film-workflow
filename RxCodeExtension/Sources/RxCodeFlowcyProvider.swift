import Foundation
import RxCodeExtensionSDK

struct RxCodeFlowcyProvider: FilmFlowcyProviding {
    let host: RxCodeHost

    func availableModels() async throws -> [String] { ["azure"] }

    func availableVoices(language: String) async throws -> [String] {
        try await host.flowcy.speech.availableVoices(language: language)
    }

    func generateSpeech(_ request: FilmSpeechRequest) async throws -> FilmAudioResource {
        // Text and voice are bound to the checked host document, never supplied by the extension.
        guard case .pending(let job) = try await host.flowcy.speech.generate(job: request.job, scene: request.scene),
              job == request.job else { throw ExtensionCallError.permissionDenied }
        return .job(job, scene: request.scene)
    }
}
