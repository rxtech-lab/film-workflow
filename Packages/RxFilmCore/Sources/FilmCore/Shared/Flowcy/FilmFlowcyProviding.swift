import Foundation

/// An extension receives an opaque job reference instead of audio bytes or credentials.
nonisolated enum FilmAudioResource: Sendable {
    case audio(Data)
    case job(UUID, scene: Int)
}

nonisolated struct FilmSpeechRequest: Sendable {
    let job: UUID
    let scene: Int
    let text: String
    let voice: String
    let language: String
}

protocol FilmFlowcyProviding: Sendable {
    func availableModels() async throws -> [String]
    func availableVoices(language: String) async throws -> [String]
    func generateSpeech(_ request: FilmSpeechRequest) async throws -> FilmAudioResource
}
