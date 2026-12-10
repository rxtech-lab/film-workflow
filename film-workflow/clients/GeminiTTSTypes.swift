import Foundation

enum GeminiTTSError: LocalizedError {
    case noSpeakers
    case invalidResponse
    case apiError(String)
    case noAudioInResponse
    case httpError(Int)

    var errorDescription: String? {
        switch self {
        case .noSpeakers:
            return "Add at least one speaker before generating."
        case .invalidResponse:
            return "Invalid response from the API."
        case .apiError(let message):
            return "API error: \(message)"
        case .noAudioInResponse:
            return "No audio data found in the API response."
        case .httpError(let code):
            return "HTTP error: \(code)"
        }
    }
}

struct GeminiTTSResponse {
    let audioData: Data
    let mimeType: String
}
