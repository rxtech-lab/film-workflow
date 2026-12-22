import Foundation

enum BackendMusicClient {
    nonisolated struct Request: Encodable {
        let model: String
        let audioReference: BackendMediaUpload.Reference?
        let prompt: String
        let responseMimeType: String?
        let images: [BackendMediaUpload.Image]
    }

    nonisolated private struct Started: Decodable {
        let jobId: String
        let status: String
        let pollUrl: String
    }

    nonisolated private struct Job: Decodable {
        struct ResultMeta: Decodable {
            let mimeType: String?
            let lyricsText: String?
            let durationSeconds: Double?
        }
        struct Failure: Decodable { let code: String?; let message: String? }
        let id: String
        let status: String
        let progressPercent: Int
        let resultUrl: String?
        let resultMeta: ResultMeta?
        let error: Failure?
    }

    static func generate(_ request: Request) async throws -> LyriaResponse {
        let started: Started
        if let jobID = FlowcyRequest.musicJob {
            started = Started(jobId: jobID, status: "processing", pollUrl: "")
        } else {
            do {
                started = try await BackendClient.flowcy.post(
                    "api/v1/ai/music", body: request, idempotencyKey: FlowcyRequest.key ?? "music:\(UUID().uuidString)"
                )
            } catch let error as BackendError {
                throw error.namingModel(request.model, capability: .music)
            }
            guard !started.jobId.isEmpty else { throw BackendError.badRequest("Missing Flowcy job ID") }
            try FlowcyRequest.musicStarted?(started.jobId)
        }

        let deadline = Date().addingTimeInterval(20 * 60)
        while Date() < deadline {
            try Task.checkCancellation()
            let job: Job = try await BackendClient.flowcy.get(
                started.pollUrl.isEmpty ? "api/v1/jobs/\(started.jobId)" : started.pollUrl
            )
            FlowcyRequest.progress?(0.95 * Double(job.progressPercent) / 100)
            switch job.status {
            case "succeeded":
                guard let rawURL = job.resultUrl, let url = URL(string: rawURL) else {
                    throw BackendError.decoding(LyriaError.noAudioInResponse)
                }
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw BackendError.server((response as? HTTPURLResponse)?.statusCode ?? 0, nil)
                }
                return LyriaResponse(
                    lyricsText: job.resultMeta?.lyricsText,
                    audioData: data,
                    mimeType: job.resultMeta?.mimeType ?? request.responseMimeType ?? "audio/wav"
                )
            case "failed", "cancelled":
                throw BackendError.jobFailed(failureText(job.error))
            default:
                try await Task.sleep(for: .seconds(2))
            }
        }
        throw BackendError.server(408, "Music generation timed out. The job may still finish in your account.")
    }

    /// What a failed job says, with its code.
    ///
    /// The server stores one sentence for every music failure — "Music
    /// generation could not be completed." — and keeps the reason in `code`
    /// (`PROVIDER_400:…`, `GOOGLE_AI_NOT_CONFIGURED`,
    /// `INVALID_PROVIDER_RESPONSE`). Reporting only the sentence leaves the
    /// caller nothing to act on and no way to tell a misconfigured account
    /// from a prompt the provider refused, so the code travels with it.
    private static func failureText(_ failure: Job.Failure?) -> String {
        let message = failure?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = failure?.code?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (message?.isEmpty == false ? message : nil, code?.isEmpty == false ? code : nil) {
        case let (message?, code?): return "\(message) (\(code))"
        case let (message?, nil): return message
        case let (nil, code?): return "Music generation failed: \(code)"
        case (nil, nil): return "Music generation failed."
        }
    }
}
