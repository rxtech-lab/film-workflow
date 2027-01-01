import Foundation

enum BackendSpeechClient {
    nonisolated private struct Speaker: Encodable {
        let name: String
        let voice: String
    }

    nonisolated private struct AzureRequest: Encodable {
        let provider = "azure"
        let ssml: String
        let format: String
    }

    nonisolated private struct GeminiRequest: Encodable {
        let provider = "gemini"
        let transcript: String
        let speakers: [Speaker]
    }

    nonisolated private struct Response: Decodable {
        let audioBase64: String
        let mimeType: String
    }

    static func generateAzure(
        speakers: [NarrativeSpeaker],
        paragraphs: [NarrativeParagraph],
        format: AzureAudioFormat,
        onProgress: (@MainActor (NarrativeGenerationProgress) -> Void)? = nil
    ) async throws -> AzureTTSResponse {
        guard !speakers.isEmpty else { throw AzureTTSError.noSpeakers }
        let batches = AzureSSMLBuilder.buildBatches(speakers: speakers, paragraphs: paragraphs)
        guard !batches.isEmpty else {
            throw AzureTTSError.apiError("There is no transcript content to synthesize.")
        }

        var chunks: [Data] = []
        for (index, ssml) in batches.enumerated() {
            await onProgress?(.synthesizing(completed: index, total: batches.count, inFlight: 1))
            let response: Response = try await BackendClient.flowcy.post(
                "api/v1/ai/speech",
                body: AzureRequest(ssml: ssml, format: format.header),
                idempotencyKey: FlowcyRequest.key.map { "\($0):\(index)" } ?? "speech:azure:\(UUID().uuidString)"
            )
            guard let data = Data(base64Encoded: response.audioBase64) else {
                throw AzureTTSError.invalidResponse
            }
            chunks.append(data)
            onProgress?(.synthesizing(completed: index + 1, total: batches.count, inFlight: 0))
        }

        if chunks.count > 1 { onProgress?(.stitching) }
        let audio = try AzureAudioStitcher.stitch(chunks, format: format)
        return AzureTTSResponse(
            audioData: audio,
            mimeType: format.mimeType,
            fileExtension: format.fileExtension,
            ssml: AzureSSMLBuilder.build(speakers: speakers, paragraphs: paragraphs)
        )
    }

    static func generateGemini(
        transcript: String,
        speakers: [NarrativeSpeaker]
    ) async throws -> GeminiTTSResponse {
        guard !speakers.isEmpty else { throw GeminiTTSError.noSpeakers }
        let payload = speakers.prefix(2).map {
            Speaker(name: $0.displayName, voice: $0.voiceEnum.rawValue)
        }
        let response: Response = try await BackendClient.flowcy.post(
            "api/v1/ai/speech",
            body: GeminiRequest(transcript: transcript, speakers: payload),
            idempotencyKey: FlowcyRequest.key ?? "speech:gemini:\(UUID().uuidString)"
        )
        guard let data = Data(base64Encoded: response.audioBase64) else {
            throw GeminiTTSError.invalidResponse
        }
        return GeminiTTSResponse(audioData: data, mimeType: response.mimeType)
    }

    static func generateAzureSample(voiceName: String, text: String, language: String = "en-US", key: String? = nil) async throws -> Data {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let ssml = """
            <speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='\(language)'>\
            <voice name='\(voiceName)'>\(escaped)</voice></speak>
            """
        let response: Response = try await BackendClient.flowcy.post(
            "api/v1/ai/speech",
            body: AzureRequest(ssml: ssml, format: AzureAudioFormat.mp3.header),
            idempotencyKey: key ?? "speech-preview:azure:\(UUID().uuidString)"
        )
        guard let data = Data(base64Encoded: response.audioBase64) else {
            throw AzureTTSError.invalidResponse
        }
        return data
    }

    static func generateGeminiSample(voiceName: String, text: String) async throws -> Data {
        let response: Response = try await BackendClient.flowcy.post(
            "api/v1/ai/speech",
            body: GeminiRequest(
                transcript: text,
                speakers: [Speaker(name: "Narrator", voice: voiceName)]
            ),
            idempotencyKey: "speech-preview:gemini:\(UUID().uuidString)"
        )
        guard let data = Data(base64Encoded: response.audioBase64) else {
            throw GeminiTTSError.invalidResponse
        }
        return data
    }
}

struct NativeFilmFlowcyProvider: FilmFlowcyProviding {
    func availableModels() async throws -> [String] {
        try await BackendModelCatalog.shared.models().filter { $0.capability == "speech" }.map(\.id)
    }

    func availableVoices(language: String) async throws -> [String] {
        let voices: [AzureVoice] = try await BackendClient.flowcy.get(
            "api/v1/ai/voices", query: [URLQueryItem(name: "provider", value: "azure")]
        )
        return voices.filter { $0.locale == language }.map(\.shortName)
    }

    func generateSpeech(_ request: FilmSpeechRequest) async throws -> FilmAudioResource {
        guard try await availableVoices(language: request.language).contains(request.voice) else {
            throw AzureTTSError.invalidResponse
        }
        return try await .audio(BackendSpeechClient.generateAzureSample(
            voiceName: request.voice, text: request.text, language: request.language,
            key: "speech:azure:\(request.job.uuidString):\(request.scene)"
        ))
    }
}
