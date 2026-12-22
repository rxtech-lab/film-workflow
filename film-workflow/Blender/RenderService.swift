import Foundation

nonisolated struct BlenderRenderProgress: Sendable {
    let frame: Int
    let total: Int
    let stage: String
    let previewURL: URL?
    let fraction: Double
}

nonisolated struct BlenderRenderResult: Sendable {
    let scene: BlenderScene
    let frameCount: Int
    let movieURL: URL
    let thumbnailURL: URL
}

nonisolated enum BlenderRenderService {
    private struct Metadata: Decodable {
        let active: String
        let scenes: [BlenderScene]
    }

    /// The caller owns a fresh directory for each operation, including cleanup after publication.
    @concurrent static func inspect(executable: URL, source: URL, directory: URL) async throws -> BlenderInspection {
        try await run(executable: executable, source: source, directory: directory, scene: nil, transparent: false) { _ in }
        let data = try Data(contentsOf: directory.appendingPathComponent("metadata.json"))
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        guard let active = metadata.scenes.first(where: { $0.name == metadata.active }) else {
            throw BlenderFailure("Blender could not identify the active scene.")
        }
        let preview = directory.appendingPathComponent("preview.jpg")
        return BlenderInspection(active: active, scenes: metadata.scenes,
                                 thumbnailURL: FileManager.default.fileExists(atPath: preview.path) ? preview : nil)
    }

    /// `texts` and `fonts` replace text-object bodies by node ID for a language variant.
    @concurrent static func render(
        executable: URL, source: URL, directory: URL, scene: BlenderScene, transparent: Bool,
        texts: [String: String] = [:], fonts: [String: String] = [:],
        progress: @escaping @Sendable (BlenderRenderProgress) -> Void
    ) async throws -> BlenderRenderResult {
        try scene.validate()
        let movie = BlenderMovieEncoder(directory: directory, scene: scene, transparent: transparent)
        func report(_ count: Int) {
            progress(BlenderRenderProgress(frame: count, total: scene.frameCount, stage: "Rendering",
                                           previewURL: movie.previewURL(count),
                                           fraction: 0.85 * Double(count) / Double(scene.frameCount)))
        }
        report(0)
        try await run(executable: executable, source: source, directory: directory, scene: scene,
                      transparent: transparent, texts: texts, fonts: fonts, completed: report)
        return try await movie.encode(progress: progress)
    }

    private struct Request: Encodable {
        let source: String
        let scene: BlenderScene?
        let transparent: Bool
        var texts: [String: String] = [:]
        var fonts: [String: String] = [:]
    }

    private static func run(
        executable: URL, source: URL, directory: URL, scene: BlenderScene?, transparent: Bool,
        texts: [String: String] = [:], fonts: [String: String] = [:],
        completed: (Int) -> Void
    ) async throws {
        let request = Request(source: source.path, scene: scene, transparent: transparent, texts: texts, fonts: fonts)
        try await launch(executable: executable, directory: directory, python: python,
                         request: request, scene: scene, completed: completed)
    }

    /// Blender ignores PYTHONDONTWRITEBYTECODE. Stop imports from modifying the signed
    /// bundle and redirect cache lookups away from bytecode left by earlier runs.
    /// The last argument is a fresh job file (render.py or the setup test's PNG).
    static func isolatedPython(_ script: String) -> String {
        """
        import sys
        sys.dont_write_bytecode = True
        sys.pycache_prefix = sys.argv[-1] + ".pycache"
        \(script)
        """
    }

    /// Shared, isolated runner for the built-in render and scene authoring scripts.
    static func launch(
        executable: URL, directory: URL, python: String, request: some Encodable,
        scene: BlenderScene? = nil, completed: (Int) -> Void = { _ in }
    ) async throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("render.py")
        try JSONEncoder().encode(request).write(to: directory.appendingPathComponent("request.json"), options: .withoutOverwriting)
        try Data(isolatedPython(python).utf8).write(to: script, options: .withoutOverwriting)
        let log = directory.appendingPathComponent("blender.log")
        try Data().write(to: log, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["--background", "--factory-startup", "--disable-autoexec", "--offline-mode",
                             "--python-exit-code", "1", "--python", script.path]
        process.currentDirectoryURL = directory
        process.environment = ["HOME": NSHomeDirectory(), "TMPDIR": directory.path, "PATH": "/usr/bin:/bin",
                               "BLENDER_USER_RESOURCES": directory.appendingPathComponent("preferences").path]
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let progressURL = directory.appendingPathComponent("completed.json")
        var last = 0
        func report() {
            guard let scene, let data = try? Data(contentsOf: progressURL),
                  let count = try? JSONDecoder().decode(Int.self, from: data),
                  count > last, count <= scene.frameCount else { return }
            completed(count)
            last = count
        }
        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                // Wait outside the cancelled task so cleanup never races a still-writing child.
                await Task.detached {
                    for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    process.waitUntilExit()
                }.value
                throw CancellationError()
            }
            report()
            try? await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        report()
        guard process.terminationStatus == 0, last == (scene?.frameCount ?? 0) else {
            let reader = try FileHandle(forReadingFrom: log)
            defer { try? reader.close() }
            let length = try reader.seekToEnd()
            try reader.seek(toOffset: length > 4096 ? length - 4096 : 0)
            let details = String(decoding: try reader.readToEnd() ?? Data(), as: UTF8.self)
            throw BlenderFailure("Blender could not complete the operation (exit \(process.terminationStatus)).\n\(details)")
        }
    }
}
