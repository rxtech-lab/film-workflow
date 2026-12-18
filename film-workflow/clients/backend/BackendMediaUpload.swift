import Foundation

/// Upload reference media directly to Flowcy's object storage.
enum BackendMediaUpload {
    typealias Image = Reference

    nonisolated struct Reference: Encodable {
        let mimeType: String
        let objectKey: String
    }

    typealias ProgressHandler = @MainActor @Sendable (_ sent: Int64, _ total: Int64) -> Void

    nonisolated private struct Request: Encodable {
        let filename: String
        let contentType: String
        let sizeBytes: Int
    }

    nonisolated private struct Authorization: Decodable {
        let uploadUrl: String
        let objectKey: String
        let headers: [String: String]
    }

    nonisolated private final class Progress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let handler: ProgressHandler?
        init(_ handler: ProgressHandler?) { self.handler = handler }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            Task { @MainActor in handler?(totalBytesSent, totalBytesExpectedToSend) }
        }
    }

    static func image(_ data: Data, mimeType: String, onProgress: ProgressHandler? = nil) async throws -> Image {
        try await upload(data, filename: "reference-image", mimeType: mimeType, onProgress: onProgress)
    }

    static func upload(_ data: Data, filename: String, mimeType: String, onProgress: ProgressHandler?) async throws -> Reference {
        let authorization: Authorization = try await BackendClient.flowcy.post(
            "api/v1/uploads", body: Request(filename: filename, contentType: mimeType, sizeBytes: data.count)
        )
        guard let url = URL(string: authorization.uploadUrl), url.scheme == "https" else {
            throw BackendError.badRequest("Invalid reference upload URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 300
        for (name, value) in authorization.headers { request.setValue(value, forHTTPHeaderField: name) }
        onProgress?(0, Int64(data.count))
        let session = URLSession(configuration: .default, delegate: Progress(onProgress), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.upload(for: request, from: data)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BackendError.server((response as? HTTPURLResponse)?.statusCode ?? 0, "Reference upload failed.")
        }
        return Reference(mimeType: mimeType, objectKey: authorization.objectKey)
    }
}
