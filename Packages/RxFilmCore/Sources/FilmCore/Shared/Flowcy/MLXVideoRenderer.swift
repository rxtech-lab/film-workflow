import CoreGraphics
import Foundation
import MLXVideoProtocol

nonisolated enum LocalVideoGenError: LocalizedError, Equatable {
    case workerMissing
    case modelNotReady(String)
    case unsupportedMac(String)
    case insufficientMemory(required: Double, available: Int, suggestion: String?)
    case busy(projectName: String)
    case workerFailed(String)
    case workerCrashed(status: Int32)
    case noFrames
    case encodingFailed(String)
    case invalidOutput(String)
    case destinationGone
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .workerMissing:
            return String(localized: "This build of Film Studio does not include the MLX video worker.")
        case .modelNotReady(let name):
            return String(localized: "\(name) is not installed on this Mac. Download it from the Video inspector first.")
        case .unsupportedMac(let reason):
            return reason
        case .insufficientMemory(let required, let available, let suggestion):
            let base = String(localized: "This preset needs about \(Int(required.rounded())) GB of memory; this Mac has \(available) GB.")
            guard let suggestion else { return base }
            return base + " " + String(localized: "Try \(suggestion).")
        case .busy(let name):
            return String(localized: "A local video is already rendering for “\(name)”. Wait for it to finish or cancel it first.")
        case .workerFailed(let message):
            return String(localized: "Local generation failed: \(message)")
        case .workerCrashed(let status):
            return String(localized: "The local renderer stopped unexpectedly (code \(status)). Your film is unaffected — try again.")
        case .noFrames:
            return String(localized: "The local renderer finished without producing any frames.")
        case .encodingFailed(let message):
            return String(localized: "Could not save the video: \(message)")
        case .invalidOutput(let message):
            return String(localized: "The generated video failed validation: \(message)")
        case .destinationGone:
            return String(localized: "The film or video item was closed or deleted before the render finished. The result was discarded.")
        case .saveFailed(let message):
            return String(localized: "The video was rendered but could not be saved to the film: \(message)")
        }
    }
}

/// Frames produced by one render, still in the job directory.
nonisolated struct LocalRenderFrames: Sendable, Equatable {
    let url: URL
    let count: Int
    let width: Int
    let height: Int
    let fps: Int
}

/// Runs one `MLXVideoWorker` process and turns its event lines into
/// callbacks. Knows nothing about films or projects; the queue does.
nonisolated final class MLXVideoRenderer: @unchecked Sendable {
    typealias EventHandler = @Sendable (MLXVideoEvent) -> Void

    private let lock = NSLock()
    private var process: Process?
    private var stdin: FileHandle?
    private var cancelRequested = false

    /// The helper ships in `Contents/MacOS` next to the app executable.
    static var workerURL: URL? {
        if let override = ProcessInfo.processInfo.environment["FILM_STUDIO_MLX_WORKER"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return Bundle.main.url(forAuxiliaryExecutable: "MLXVideoWorker")
    }

    static var isWorkerBundled: Bool {
        guard let url = workerURL else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    /// Runs the worker to completion. Throws `CancellationError` when stopped
    /// through `cancel()` or task cancellation.
    func run(_ request: MLXVideoRequest, jobDirectory: URL, runtime: PythonVideoRuntime? = nil, image: URL? = nil, motion: URL? = nil, onEvent: @escaping EventHandler) async throws -> LocalRenderFrames {
        let lease = try MLXWorkerLock()
        defer { withExtendedLifetime(lease) {} }
        let requestURL = jobDirectory.appendingPathComponent("request.json")
        let process = Process()
        let data = try JSONEncoder().encode(request)
        if let runtime {
            guard let script = runtime.workerScript else { throw LocalVideoGenError.workerMissing }
            let root = URL(fileURLWithPath: request.modelDirectory).appending(path: ".mlx")
            process.executableURL = root.appending(path: "env/bin/python")
            process.arguments = ["-I", script.path, "generate", requestURL.path]
            var payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            payload["imagePath"] = image?.path
            payload["motionPath"] = motion?.path
            try JSONSerialization.data(withJSONObject: payload).write(to: requestURL, options: .atomic)
        } else {
            guard let workerURL = Self.workerURL, Self.isWorkerBundled else { throw LocalVideoGenError.workerMissing }
            try data.write(to: requestURL, options: .atomic)
            process.executableURL = workerURL
            process.arguments = ["generate", "--request", requestURL.path]
        }
        process.currentDirectoryURL = jobDirectory
        // A clean environment: the worker needs nothing from the user's shell.
        process.environment = [
            "TMPDIR": jobDirectory.path,
            "HOME": NSHomeDirectory(),
        ]
        if runtime != nil {
            process.environment?["HF_HUB_OFFLINE"] = "1"
            process.environment?["MPLCONFIGDIR"] = jobDirectory.path
            process.environment?["PATH"] = "/usr/bin:/bin"
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe

        let state = RunState()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            for line in state.appendStdout(data) {
                guard let event = try? JSONDecoder().decode(MLXVideoEvent.self, from: line) else { continue }
                state.observe(event)
                onEvent(event)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            state.appendStderr(data)
        }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                    lock.withLock {
                        self.process = process
                        self.stdin = inPipe.fileHandleForWriting
                    }
                    if Task.isCancelled { cancel() }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: LocalVideoGenError.workerFailed(error.localizedDescription))
                }
            }
        } onCancel: {
            cancel()
        }
        // Drain whatever arrived between the last read and exit.
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        if let rest = try? outPipe.fileHandleForReading.readToEnd() {
            for line in state.appendStdout(rest + Data([0x0A])) {
                if let event = try? JSONDecoder().decode(MLXVideoEvent.self, from: line) { state.observe(event); onEvent(event) }
            }
        }
        lock.withLock { self.process = nil; self.stdin = nil }

        let wasCancelled = lock.withLock { cancelRequested }
        if wasCancelled || status == MLXVideoWorkerInfo.cancelledExitCode { throw CancellationError() }
        if let message = state.failure { throw LocalVideoGenError.workerFailed(message) }
        guard status == 0 else {
            if process.terminationReason == .uncaughtSignal { throw LocalVideoGenError.workerCrashed(status: status) }
            let tail = state.stderrTail
            throw tail.isEmpty ? LocalVideoGenError.workerCrashed(status: status) : LocalVideoGenError.workerFailed(tail)
        }
        guard let frames = state.frames else { throw LocalVideoGenError.noFrames }
        return frames
    }

    func send(_ command: MLXVideoCommand) {
        lock.withLock {
            guard let stdin else { return }
            var data = Data(command.rawValue.utf8)
            data.append(0x0A)
            try? stdin.write(contentsOf: data)
        }
    }

    /// Asks the worker to stop after the current step, then escalates: SIGTERM
    /// after 3 s and SIGKILL after 10 s so a hung Metal kernel cannot keep the
    /// process (and its memory) alive.
    func cancel() {
        let pid: Int32? = lock.withLock {
            cancelRequested = true
            return process?.isRunning == true ? process?.processIdentifier : nil
        }
        send(.cancel)
        guard let pid else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if kill(pid, 0) == 0 { kill(pid, SIGTERM) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }

    /// Mutable parsing state shared with the pipe handlers.
    private final class RunState: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = JSONLineBuffer()
        private var stderr = Data()
        private(set) var frames: LocalRenderFrames?
        private(set) var failure: String?

        func appendStdout(_ data: Data) -> [Data] { lock.withLock { buffer.append(data) } }

        func appendStderr(_ data: Data) {
            lock.withLock {
                stderr.append(data)
                if stderr.count > 16_384 { stderr = stderr.suffix(16_384) }
            }
        }

        var stderrTail: String {
            lock.withLock {
                let text = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                return text.split(separator: "\n").suffix(3).joined(separator: "\n")
            }
        }

        func observe(_ event: MLXVideoEvent) {
            lock.withLock {
                switch event {
                case .frames(let path, let count, let width, let height, let fps):
                    frames = LocalRenderFrames(url: URL(fileURLWithPath: path), count: count, width: width, height: height, fps: fps)
                case .failed(let message):
                    failure = message
                default:
                    break
                }
            }
        }
    }

    /// Raw RGB24 → CGImage, for previews.
    static func image(fromRGBFile url: URL, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, let data = try? Data(contentsOf: url), data.count == width * height * 3,
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
