import FilmCoreProtocol
import Foundation

/// The publishing half of the FlowcyCut backend.
///
/// Requests go through `send` so tests and previews can answer them without an
/// account or a server.
nonisolated struct SocialAPI: Sendable {
    typealias Transport = @Sendable (_ method: String, _ path: String, _ body: Data?) async throws -> Data
    let send: Transport

    static let live = SocialAPI { method, path, body in
        try await BackendClient.shared.data("api/v1/social/" + path, method: method, body: body,
                                            contentType: body == nil ? nil : "application/json")
    }

    /// The one the app uses. Swapped for sample data by `-socialSampleData`.
    static let shared: SocialAPI = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-socialSampleData") { return .sample }
        #endif
        return .live
    }()

    nonisolated static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = (try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
                ?? (try? Date(text, strategy: .iso8601)) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a date: \(text)"))
        }
        return decoder
    }()

    nonisolated static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)) + "Z")
        }
        return encoder
    }()

    private func call<Response: Decodable>(_ method: String, _ path: String, body: (any Encodable)? = nil) async throws -> Response {
        let data = try await send(method, path, try body.map { try Self.encoder.encode($0) })
        do { return try Self.decoder.decode(Response.self, from: data) }
        catch { throw BackendError.decoding(error) }
    }

    // MARK: - Channels

    nonisolated private struct Platforms: Decodable { let platforms: [SocialPlatform] }
    nonisolated struct SignIn: Decodable, Sendable { let state: String; let url: String; let callbackScheme: String }
    nonisolated private struct Ticket: Encodable { let state: String; let ticket: String }
    nonisolated private struct Connected: Decodable { let account: SocialAccount }
    nonisolated private struct Empty: Codable {}

    func platforms() async throws -> [SocialPlatform] {
        let response: Platforms = try await call("GET", "platforms")
        return response.platforms
    }

    func startSignIn(_ platform: String) async throws -> SignIn {
        try await call("POST", "oauth/\(platform)/start", body: Empty())
    }

    func finishSignIn(_ platform: String, state: String, ticket: String) async throws -> SocialAccount {
        let response: Connected = try await call("POST", "oauth/\(platform)/finish", body: Ticket(state: state, ticket: ticket))
        return response.account
    }

    func disconnect(_ account: SocialAccount) async throws {
        _ = try await send("DELETE", "accounts/\(account.id)", nil)
    }

    // MARK: - Publishing

    nonisolated private struct Form: Decodable { let schema: PublishFormSchema }

    func form(for platform: String) async throws -> PublishFormSchema {
        let response: Form = try await call("GET", "publish-form/\(platform)")
        return response.schema
    }

    nonisolated struct File: Encodable, Sendable { let contentType: String; let sizeBytes: Int }

    nonisolated struct NewPublication: Encodable, Sendable {
        let accountId: String
        let fields: [String: PublishValue]
        var language: String?
        var filmId: String?
        var filmTitle: String?
        var sequenceId: String?
        var sequenceName: String?
        var outline: String?
        let durationSeconds: Double
        let video: File
        var thumbnail: File?
    }

    nonisolated struct Upload: Decodable, Sendable { let url: String; let headers: [String: String] }
    nonisolated struct Uploads: Decodable, Sendable { let video: Upload; let thumbnail: Upload? }
    nonisolated struct Created: Decodable, Sendable { let publication: Publication; let uploads: Uploads }
    nonisolated private struct Single: Decodable { let publication: Publication }
    nonisolated private struct Many: Decodable { let publications: [Publication] }

    func create(_ publication: NewPublication) async throws -> Created {
        try await call("POST", "publications", body: publication)
    }

    func start(_ id: String) async throws -> Publication {
        let response: Single = try await call("POST", "publications/\(id)/start", body: Empty())
        return response.publication
    }

    func publications() async throws -> [Publication] {
        let response: Many = try await call("GET", "publications")
        return response.publications
    }

    func detail(_ id: String) async throws -> PublicationDetail {
        try await call("GET", "publications/\(id)")
    }

    func remove(_ id: String) async throws {
        _ = try await send("DELETE", "publications/\(id)", nil)
    }

    // MARK: - Analytics

    nonisolated struct SyncResult: Decodable, Sendable { let synced: Int; let failed: Int; let needsReconnect: Bool }
    nonisolated private struct SyncRequest: Encodable { let publicationId: String? }

    @discardableResult
    func sync(_ id: String? = nil) async throws -> SyncResult {
        try await call("POST", "sync", body: SyncRequest(publicationId: id))
    }

    nonisolated struct Reports: Decodable, Sendable { let general: PerformanceReport?; let videos: [PerformanceReport] }
    nonisolated private struct ReportUpdate: Encodable { let content: ReportContent; let model: String?; let metricsThrough: Date? }
    nonisolated private struct ReportResponse: Decodable { let report: PerformanceReport }

    func reports() async throws -> Reports { try await call("GET", "report") }

    /// Replaces the report for one video, or the general one when `publicationID` is nil.
    func saveReport(_ content: ReportContent, publicationID: String?, model: String, metricsThrough: Date?) async throws -> PerformanceReport {
        let path = publicationID.map { "publications/\($0)/report" } ?? "report"
        let response: ReportResponse = try await call("PUT", path, body: ReportUpdate(content: content, model: model, metricsThrough: metricsThrough))
        return response.report
    }

    // MARK: - Files

    nonisolated private final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let handler: @MainActor @Sendable (Double) -> Void
        init(_ handler: @escaping @MainActor @Sendable (Double) -> Void) { self.handler = handler }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            guard totalBytesExpectedToSend > 0 else { return }
            let fraction = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
            Task { @MainActor in handler(fraction) }
        }
    }

    /// Sends a file straight to storage, so its size never meets the
    /// serverless request limit. Streams from disk.
    static func upload(_ file: URL, to upload: Upload, onProgress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }) async throws {
        guard let url = URL(string: upload.url), url.scheme == "https" else {
            throw BackendError.badRequest(String(localized: "The server returned an unusable upload address."))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (name, value) in upload.headers { request.setValue(value, forHTTPHeaderField: name) }
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 5 * 60
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        let session = URLSession(configuration: configuration, delegate: UploadProgress(onProgress), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.upload(for: request, fromFile: file)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw BackendError.server(status, String(localized: "The video could not be uploaded (\(status)). Try again."))
        }
    }
}
