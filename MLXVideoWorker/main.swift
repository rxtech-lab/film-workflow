import Darwin
import Foundation
import MLX
import MLXVideoProtocol
import WanMLX

// Film Studio's local video worker. It runs one render per process:
//
//   MLXVideoWorker generate --request <job>/request.json
//   MLXVideoWorker --version
//
// Events go to stdout as JSON lines (see `MLXVideoEvent`), commands arrive
// on stdin. The worker never touches the network; it only reads the
// verified model directory and writes inside the job's output directory.

/// State shared between the render thread, stdin and signal handlers.
final class WorkerState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var previews = true

    var isCancelled: Bool { lock.withLock { cancelled } }
    var previewsEnabled: Bool { lock.withLock { previews } }
    func cancel() { lock.withLock { cancelled = true } }
    func setPreviews(_ enabled: Bool) { lock.withLock { previews = enabled } }

    private let outputLock = NSLock()
    func emit(_ event: MLXVideoEvent) {
        outputLock.withLock {
            FileHandle.standardOutput.write(event.line())
        }
    }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("[MLXVideoWorker] \(message)\n".utf8))
}

func fail(_ state: WorkerState, _ message: String, code: Int32 = 1) -> Never {
    state.emit(.failed(message: message))
    exit(code)
}

let arguments = CommandLine.arguments
if arguments.contains("--version") {
    print(MLXVideoWorkerInfo.runtimeVersion)
    exit(0)
}
guard arguments.count >= 4, arguments[1] == "generate", arguments[2] == "--request" else {
    log("usage: MLXVideoWorker generate --request <request.json> | --version")
    exit(64)
}

let state = WorkerState()

let request: MLXVideoRequest
do {
    request = try JSONDecoder().decode(MLXVideoRequest.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[3])))
} catch {
    fail(state, "Couldn't read the render request: \(error.localizedDescription)", code: 65)
}
state.setPreviews(request.previewsEnabled)

// MARK: - Lifetime: parent process, SIGTERM, stdin

let controlQueue = DispatchQueue(label: "MLXVideoWorker.control")

// Exit as soon as Film Studio goes away so a crashed app never leaves a
// multi-gigabyte render behind.
if request.parentPID > 0 {
    if kill(request.parentPID, 0) != 0 && errno == ESRCH { exit(MLXVideoWorkerInfo.cancelledExitCode) }
    let parentWatch = DispatchSource.makeProcessSource(identifier: request.parentPID, eventMask: .exit, queue: controlQueue)
    parentWatch.setEventHandler { _exit(MLXVideoWorkerInfo.cancelledExitCode) }
    parentWatch.resume()
    RetainedSources.add(parentWatch)
}

enum RetainedSources {
    nonisolated(unsafe) private static var sources: [DispatchSourceProtocol] = []
    static func add(_ source: DispatchSourceProtocol) { sources.append(source) }
}

// SIGTERM finishes the current step and exits; a hard deadline covers a
// step that never returns.
signal(SIGTERM, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: controlQueue)
termSource.setEventHandler {
    state.cancel()
    controlQueue.asyncAfter(deadline: .now() + 5) { _exit(MLXVideoWorkerInfo.cancelledExitCode) }
}
termSource.resume()
RetainedSources.add(termSource)

let stdinThread = Thread {
    while let line = readLine(strippingNewline: true) {
        switch MLXVideoCommand(rawValue: line.trimmingCharacters(in: .whitespaces)) {
        case .cancel: state.cancel()
        case .disablePreviews: state.setPreviews(false)
        case .enablePreviews: state.setPreviews(true)
        case nil: log("ignoring unknown command \(line)")
        }
    }
    // stdin closed: the app is gone or no longer listening.
    state.cancel()
}
stdinThread.start()

// MARK: - Render

guard request.modelName == "t2v-1.3B" else {
    fail(state, "This version of Film Studio can't run the model \(request.modelName).")
}
let outputDirectory = URL(fileURLWithPath: request.outputDirectory, isDirectory: true)
do {
    try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
} catch {
    fail(state, "Couldn't create the render folder: \(error.localizedDescription)")
}

if request.disableCache { Memory.cacheLimit = 0 }
state.emit(.stage(.preparing))

let fps = 16
var previewCounter = 0
let options = WanGenerationOptions(
    prompt: request.prompt,
    negativePrompt: request.negativePrompt,
    width: request.width,
    height: request.height,
    frames: request.frames,
    steps: request.steps,
    guidance: request.guidance,
    shift: request.shift,
    seed: request.seed,
    previewInterval: max(1, request.steps / 10)
)

let frames: MLXArray
do {
    let pipeline = try WanPipeline(modelDirectory: URL(fileURLWithPath: request.modelDirectory, isDirectory: true))
    frames = try pipeline.generate(
        options,
        isCancelled: { state.isCancelled },
        previewsEnabled: { state.previewsEnabled },
        onEvent: { event in
            switch event {
            case .stage(let stage):
                state.emit(.stage(stage))
            case .step(let index, let total):
                state.emit(.step(index: index, total: total))
            case .memory(let active, let peak):
                state.emit(.memory(activeBytes: Int64(active), peakBytes: Int64(peak)))
            case .preview(let data, let width, let height):
                // Two rotating files so the app never reads a half-written one.
                let url = outputDirectory.appendingPathComponent("preview-\(previewCounter % 2).rgb")
                previewCounter += 1
                if (try? data.write(to: url, options: .atomic)) != nil {
                    state.emit(.preview(path: url.path, width: width, height: height))
                }
            }
        }
    )
} catch is CancellationError {
    exit(MLXVideoWorkerInfo.cancelledExitCode)
} catch {
    if state.isCancelled { exit(MLXVideoWorkerInfo.cancelledExitCode) }
    fail(state, "\(error)")
}
if state.isCancelled { exit(MLXVideoWorkerInfo.cancelledExitCode) }

// MARK: - Write frames

state.emit(.stage(.writing))
let shape = frames.shape
guard shape.count == 4, shape[3] == 3, shape[1] == request.height, shape[2] == request.width, shape[0] > 0 else {
    fail(state, "The model returned frames of an unexpected size \(shape).")
}
let framesURL = outputDirectory.appendingPathComponent("frames.rgb")
do {
    FileManager.default.createFile(atPath: framesURL.path, contents: nil)
    let handle = try FileHandle(forWritingTo: framesURL)
    defer { try? handle.close() }
    for index in 0 ..< shape[0] {
        if state.isCancelled { exit(MLXVideoWorkerInfo.cancelledExitCode) }
        try handle.write(contentsOf: frames[index].asData(access: .copy).data)
    }
    try handle.synchronize()
} catch {
    fail(state, "Couldn't write the rendered frames: \(error.localizedDescription)")
}

state.emit(.frames(path: framesURL.path, count: shape[0], width: shape[2], height: shape[1], fps: fps))
state.emit(.finished)
exit(0)
