import CryptoKit
import Foundation

nonisolated enum LocalModelDownloadError: LocalizedError, Equatable {
    case disallowedHost(String)
    case httpStatus(Int)
    case unexpectedRange
    case insufficientDisk(required: Int64, available: Int64)
    case checksumMismatch(path: String)
    case unsupportedMac
    case modelInUse
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .disallowedHost(let host):
            return String(localized: "The download was redirected to an unexpected server (\(host)) and was stopped.")
        case .httpStatus(let code):
            return String(localized: "Hugging Face returned HTTP \(code).")
        case .unexpectedRange:
            return String(localized: "The server returned a different part of the file than requested.")
        case .insufficientDisk(let required, let available):
            let need = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
            let have = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            return String(localized: "Not enough disk space. The model needs \(need) more, but only \(have) is available.")
        case .checksumMismatch(let path):
            return String(localized: "\(path) is damaged and could not be repaired after downloading it again.")
        case .unsupportedMac:
            return String(localized: "Local video generation requires a Mac with Apple silicon.")
        case .modelInUse:
            return String(localized: "This model is rendering a video. Wait for it to finish or cancel it first.")
        case .writeFailed(let message):
            return String(localized: "Could not write the model file: \(message)")
        }
    }
}

/// Resumable single-file downloads from Hugging Face.
///
/// Bytes are appended to a `.part` file as they arrive, so pausing, a lost
/// connection or a quit keeps everything already received and the next
/// attempt continues with an HTTP `Range` request. Redirects are followed only
/// to Hugging Face's own hosts.
nonisolated final class HuggingFaceDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias ByteHandler = @Sendable (_ fileBytes: Int64) -> Void

    private let lock = NSLock()
    private var session: URLSession!
    private var active: ActiveTransfer?

    private final class ActiveTransfer {
        let task: URLSessionDataTask
        let partURL: URL
        let requestedOffset: Int64
        let onBytes: ByteHandler
        var handle: FileHandle?
        var written: Int64
        var failure: Error?
        var continuation: CheckedContinuation<Void, Error>?

        init(task: URLSessionDataTask, partURL: URL, offset: Int64, onBytes: @escaping ByteHandler) {
            self.task = task
            self.partURL = partURL
            self.requestedOffset = offset
            self.written = offset
            self.onBytes = onBytes
        }
    }

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60 * 60 * 24
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "FilmStudio-ModelDownloader/1"]
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func finish() { session.finishTasksAndInvalidate() }

    /// Downloads (or finishes downloading) `url` into `partURL`. Returns once
    /// the file holds `expectedSize` bytes. Integrity is checked separately.
    func download(_ url: URL, to partURL: URL, expectedSize: Int64, onBytes: @escaping ByteHandler) async throws {
        guard url.scheme == "https", LocalVideoModelCatalog.isAllowedDownloadHost(url.host) else {
            throw LocalModelDownloadError.disallowedHost(url.host ?? "")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: partURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var offset = Self.fileSize(partURL)
        if offset > expectedSize {
            try? fm.removeItem(at: partURL)
            offset = 0
        }
        onBytes(offset)
        if offset == expectedSize { return }
        if !fm.fileExists(atPath: partURL.path) {
            guard fm.createFile(atPath: partURL.path, contents: nil) else {
                throw LocalModelDownloadError.writeFailed(partURL.lastPathComponent)
            }
        }

        var request = URLRequest(url: url)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = session.dataTask(with: request)
                let transfer = ActiveTransfer(task: task, partURL: partURL, offset: offset, onBytes: onBytes)
                transfer.continuation = continuation
                lock.withLock { active = transfer }
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            lock.withLock { active?.task.cancel() }
        }

        let size = Self.fileSize(partURL)
        if size != expectedSize {
            // A short body without an error is a dropped connection; the
            // caller retries and the next attempt resumes from here.
            throw URLError(.networkConnectionLost)
        }
    }

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.scheme == "https", LocalVideoModelCatalog.isAllowedDownloadHost(request.url?.host) else {
            lock.withLock { active?.failure = LocalModelDownloadError.disallowedHost(request.url?.host ?? "") }
            completionHandler(nil)
            task.cancel()
            return
        }
        var next = request
        if let range = task.originalRequest?.value(forHTTPHeaderField: "Range") {
            next.setValue(range, forHTTPHeaderField: "Range")
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let disposition: URLSession.ResponseDisposition = lock.withLock {
            guard let transfer = active, transfer.task === dataTask else { return .cancel }
            guard let http = response as? HTTPURLResponse else {
                transfer.failure = URLError(.badServerResponse)
                return .cancel
            }
            do {
                let handle = try FileHandle(forWritingTo: transfer.partURL)
                switch http.statusCode {
                case 206:
                    let start = Self.rangeStart(http.value(forHTTPHeaderField: "Content-Range"))
                    guard start == transfer.requestedOffset else {
                        try? handle.close()
                        transfer.failure = LocalModelDownloadError.unexpectedRange
                        return .cancel
                    }
                    try handle.seek(toOffset: UInt64(transfer.requestedOffset))
                    try handle.truncate(atOffset: UInt64(transfer.requestedOffset))
                case 200:
                    // The server ignored the range: start the file over.
                    try handle.truncate(atOffset: 0)
                    transfer.written = 0
                default:
                    try? handle.close()
                    transfer.failure = LocalModelDownloadError.httpStatus(http.statusCode)
                    return .cancel
                }
                transfer.handle = handle
                return .allow
            } catch {
                transfer.failure = LocalModelDownloadError.writeFailed(error.localizedDescription)
                return .cancel
            }
        }
        completionHandler(disposition)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let update: (ByteHandler, Int64)? = lock.withLock {
            guard let transfer = active, transfer.task === dataTask, let handle = transfer.handle else { return nil }
            do {
                try handle.write(contentsOf: data)
                transfer.written += Int64(data.count)
                return (transfer.onBytes, transfer.written)
            } catch {
                transfer.failure = LocalModelDownloadError.writeFailed(error.localizedDescription)
                dataTask.cancel()
                return nil
            }
        }
        if let (handler, written) = update { handler(written) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let finished: (CheckedContinuation<Void, Error>, Error?)? = lock.withLock {
            guard let transfer = active, transfer.task === task, let continuation = transfer.continuation else { return nil }
            try? transfer.handle?.synchronize()
            try? transfer.handle?.close()
            transfer.handle = nil
            transfer.continuation = nil
            active = nil
            if let failure = transfer.failure { return (continuation, failure) }
            if let urlError = error as? URLError, urlError.code == .cancelled { return (continuation, CancellationError()) }
            return (continuation, error)
        }
        guard let (continuation, failure) = finished else { return }
        if let failure { continuation.resume(throwing: failure) } else { continuation.resume() }
    }

    /// `bytes 100-199/1000` → 100.
    static func rangeStart(_ header: String?) -> Int64? {
        guard let header, let bytes = header.split(separator: " ").last,
              let start = bytes.split(separator: "-").first else { return nil }
        return Int64(start)
    }
}

/// Streaming SHA-256 of large files, reporting bytes as it goes.
nonisolated enum FileHasher {
    /// Git object identity for ordinary Hub files that have no LFS checksum.
    static func gitBlob(of url: URL) throws -> String {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(HuggingFaceDownloader.fileSize(url))\0".utf8))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(of url: URL, chunkSize: Int = 8 << 20, onBytes: ((Int64) -> Void)? = nil) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try autoreleasepool { try handle.read(upToCount: chunkSize) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
            onBytes?(total)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
