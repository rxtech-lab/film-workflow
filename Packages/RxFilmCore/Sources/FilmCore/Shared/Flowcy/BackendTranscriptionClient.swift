import Foundation

nonisolated enum BackendTranscriptionClient {
    private static let route = "api/v1/transcriptions"

    struct Model: Decodable {
        let modelId: String
        let provider: String
        let maxBytes: Int
        let prompt: Bool
        let diarization: Bool
    }
    private struct Models: Decodable { let models: [Model] }

    struct UploadRequest: Encodable {
        let filename: String
        let contentType: String
        let sizeBytes: Int
    }
    private struct Authorization: Decodable {
        let uploadUrl: URL
        let objectKey: String
        let headers: [String: String]
    }

    struct Submission: Encodable {
        let objectKey: String
        let model: String
        let filename: String
        let language: String?
        let prompt: String?
        let diarization: Bool
        let maxSpeakers: Int?
    }
    private struct Receipt: Decodable { let key: String }

    struct Job: Decodable {
        enum Status: String, Decodable { case queued, processing, succeeded, failed }
        struct Word: Decodable {
            let text: String
            let startMs: Int
            let endMs: Int
        }
        struct Cue: Decodable {
            let words: [Word]?
            let startMs: Int
            let endMs: Int
            let speaker: Int
            let text: String
        }
        struct Failure: Decodable { let code: String; let message: String }

        let status: Status
        let progressPercent: Int
        let durationMs: Int?
        let language: String?
        let segments: [Cue]?
        let estimatedTiming: Bool
        let error: Failure?

        func transcript(provider: CaptionProvider, duration: Int, includeWords: Bool = true) throws -> CaptionTranscript {
            let phrases = (segments ?? []).map { cue in
                let words = (includeWords ? cue.words ?? [] : []).compactMap { word -> CaptionWordTiming? in
                    guard !word.text.isEmpty, word.startMs >= 0, word.endMs >= word.startMs else { return nil }
                    return CaptionWordTiming(text: word.text, offsetMs: word.startMs,
                                             durationMs: word.endMs - word.startMs)
                }
                return CaptionPhrase(speaker: cue.speaker, offsetMs: cue.startMs,
                              durationMs: cue.endMs - cue.startMs, text: cue.text, locale: language ?? "", words: words,
                              measuredCueTiming: !estimatedTiming)
            }
            guard !phrases.isEmpty else { throw CaptionTranscriberError.noSpeechFound }
            return CaptionTranscript(durationMs: durationMs ?? duration, phrases: phrases,
                                     providerName: provider.rawValue, detectedLanguage: language ?? "")
        }
    }

    typealias Progress = @MainActor @Sendable (CaptionProgress) -> Void

    static func transcribe(provider: CaptionProvider, request: CaptionTranscribeRequest,
                           config: AppConfig, options: CaptionProviderOptions,
                           onProgress: Progress?) async throws -> CaptionTranscript {
        guard let source = provider.flowcyProvider else {
            return try await WhisperCaptionClient.transcribe(request: request, config: config,
                                                             options: options, onProgress: onProgress)
        }
        let response: Models = try await BackendClient.flowcy.get(route + "/models")
        let preferred = options.model.isEmpty ? config.subscriptionTranscriptionModel : options.model
        let model = try selectModel(for: source, configured: preferred, models: response.models)

        await onProgress?(.preparing(detail: "Preparing audio for Flowcy"))
        let prepared = try await CaptionAudioCompressor.compressForUpload(request)
        defer { if let temporary = prepared.temporaryURL { try? FileManager.default.removeItem(at: temporary) } }
        let audio = prepared.request
        let chunks = try await CaptionAudioChunker.chunk(
            audio.audioURL, durationMs: audio.durationMs, sizeBytes: audio.sizeBytes,
            maxDurationMs: provider == .azure ? 2 * 60 * 60 * 1000 : CaptionAudioChunker.defaultMaxDurationMs,
            maxBytes: model.maxBytes
        )
        defer { CaptionAudioChunker.cleanUp(chunks) }
        var parts: [(transcript: CaptionTranscript, startMs: Int)] = []
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            do {
                let objectKey = try await upload(chunk.url, maxBytes: model.maxBytes, onProgress: onProgress)
                let language = request.languageHint.trimmingCharacters(in: .whitespacesAndNewlines)
                let prompt = options.termsHint.trimmingCharacters(in: .whitespacesAndNewlines)
                let diarize = request.diarizationEnabled && model.diarization
                let body = Submission(objectKey: objectKey, model: model.modelId, filename: chunk.url.lastPathComponent,
                                      language: language.isEmpty ? nil : language,
                                      prompt: model.prompt && !prompt.isEmpty ? String(prompt.prefix(1000)) : nil,
                                      diarization: diarize, maxSpeakers: diarize ? clampCaptionMaxSpeakers(request.maxSpeakers) : nil)
                let key = FlowcyRequest.key.map { "transcribe:\($0):\(source):\(index)" } ?? UUID().uuidString
                let receipt: Receipt = try await post(route, body: body, key: key)
                let result = try await waitForResult(key: receipt.key, chunk: index, total: chunks.count, onProgress: onProgress)
                let transcript = try result.transcript(provider: provider, duration: chunk.durationMs,
                                                       includeWords: request.wordTimestampsEnabled)
                parts.append((transcript, chunk.startMs))
            } catch let error as BackendError {
                throw error.namingModel(model.modelId, capability: .transcription)
            }
        }
        await onProgress?(.buildingCues)
        return CaptionAudioChunker.merge(parts, totalDurationMs: request.durationMs, providerName: provider.rawValue)
    }

    static func selectModel(for provider: String, configured: String, models: [Model]) throws -> Model {
        let candidates = models.filter { $0.provider == provider && $0.maxBytes > 0 }
        let wanted = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let model = candidates.first(where: { $0.modelId == wanted }) ?? candidates.first else {
            throw BackendError.modelUnavailable(model: wanted, capability: .transcription)
        }
        return model
    }

    private static func post<Body: Encodable, Response: Decodable>(
        _ path: String, body: Body, key: String? = nil
    ) async throws -> Response {
        // This Flowcy API uses camelCase, including objectKey and maxSpeakers.
        let data = try await BackendClient.flowcy.data(path, method: "POST", body: JSONEncoder().encode(body),
                                                       contentType: "application/json", idempotencyKey: key)
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private static func upload(_ file: URL, maxBytes: Int, onProgress: Progress?) async throws -> String {
        let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, bytes <= maxBytes else {
            throw CaptionTranscriberError.unsupportedAudio("The audio is empty or exceeds the selected model’s upload limit.")
        }
        let authorization: Authorization = try await post(route + "/uploads", body: UploadRequest(
            filename: file.lastPathComponent, contentType: AudioProbe.mimeType(for: file), sizeBytes: bytes
        ))
        guard authorization.uploadUrl.scheme == "https", authorization.uploadUrl.host != nil else {
            throw BackendError.badRequest("Flowcy returned an invalid storage upload URL.")
        }
        var request = URLRequest(url: authorization.uploadUrl)
        request.httpMethod = "PUT"
        request.timeoutInterval = 1800
        for (header, value) in authorization.headers { request.setValue(value, forHTTPHeaderField: header) }
        await onProgress?(.uploading(bytesSent: 0, totalBytes: Int64(bytes)))
        let progress = CaptionUploadProgressDelegate { sent, total in
            Task { @MainActor in onProgress?(.uploading(bytesSent: sent, totalBytes: total)) }
        }
        let (_, response) = try await URLSession.shared.upload(for: request, fromFile: file, delegate: progress)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BackendError.server((response as? HTTPURLResponse)?.statusCode ?? 0, "The audio upload failed.")
        }
        return authorization.objectKey
    }

    private static func waitForResult(key: String, chunk: Int, total: Int, onProgress: Progress?) async throws -> Job {
        guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else {
            throw BackendError.badRequest("Flowcy returned an invalid transcription key.")
        }
        var retryCount = 0
        while true {
            try Task.checkCancellation()
            let result: Job
            do {
                result = try await BackendClient.flowcy.get(route + "/" + key)
                retryCount = 0
            } catch {
                // The job keeps running on Flowcy. Recheck the same key after a
                // transient failure rather than starting a second, billable job.
                guard retryCount < 4, retryablePollError(error) else { throw error }
                retryCount += 1
                try await Task.sleep(for: .seconds(2 * retryCount))
                continue
            }
            switch result.status {
            case .succeeded: return result
            case .failed:
                if result.error?.code == "no_speech" { throw CaptionTranscriberError.noSpeechFound }
                if result.error?.code == "model_not_allowed" {
                    throw BackendError.modelUnavailable(model: "", capability: .transcription)
                }
                throw BackendError.jobFailed(result.error?.message ?? "Flowcy could not transcribe this audio.")
            case .queued, .processing:
                let fraction = (Double(chunk) + Double(result.progressPercent) / 100) / Double(total)
                await onProgress?(.transcribing(chunk: chunk + 1, totalChunks: total, fraction: fraction))
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    private static func retryablePollError(_ error: Error) -> Bool {
        if let network = error as? URLError {
            return [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost].contains(network.code)
        }
        if case BackendError.server(let status, _) = error {
            return status == 408 || status == 429 || (500...599).contains(status)
        }
        return false
    }
}
