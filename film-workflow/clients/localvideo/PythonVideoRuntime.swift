import Foundation

nonisolated enum PythonVideoRuntime: String, Sendable {
    case animate = "Wan-AI/Wan2.2-Animate-14B"
    case ti2v = "Wan-AI/Wan2.2-TI2V-5B"
    case t2v = "Wan-AI/Wan2.2-T2V-A14B"
    case i2v = "Wan-AI/Wan2.2-I2V-A14B"

    case diffusersText = "diffusers-text"
    case diffusersImage = "diffusers-image"

    var isDiffusers: Bool { self == .diffusersText || self == .diffusersImage }
    var workerScript: URL? {
        isDiffusers ? Bundle.main.url(forResource: "DiffusersWorker", withExtension: "py") : Self.script
    }
    var runtimeVersion: String { isDiffusers ? "diffusers-0.36.0-v1" : Self.version }
    var requiresImage: Bool { self == .animate || self == .i2v || self == .diffusersImage }
    var needsMotion: Bool { self == .animate }
    var acceptsImage: Bool { self != .t2v && self != .diffusersText }
    var engine: String { isDiffusers ? "Diffusers · Metal" : self == .animate ? "Spielberg + mlx-video" : "mlx-video" }
    var setupBytes: Int64 { (isDiffusers ? 3 : self == .animate ? 36 : self == .ti2v ? 35 : 85) * 1_000_000_000 }
    var artifacts: [String] {
        let common = ["config.json", "t5_encoder.safetensors", "vae.safetensors"]
        switch self {
        case .diffusersText, .diffusersImage: return []
        case .animate: return common + ["animate_dit.safetensors", "clip_visual.safetensors"]
        case .ti2v: return common + ["model.safetensors"]
        default: return common + ["low_noise_model.safetensors", "high_noise_model.safetensors"]
        }
    }

    static var script: URL? { Bundle.main.url(forResource: "WanWorker", withExtension: "py") }
    static let version = "wan-mlx-87db56a-f692f93-v1"
    static let models: [LocalVideoModelDescriptor] = {
        guard let url = Bundle.main.url(forResource: "WanCheckpoints", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let packages = try? JSONDecoder().decode([HubModelPackage].self, from: data) else { return [] }
        return packages.compactMap { package in
            guard let kind = Self(rawValue: package.repository), (try? package.validate()) != nil else { return nil }
            let name = String(package.repository.dropFirst("Wan-AI/".count))
            let fps = kind == .animate ? 30 : kind == .ti2v ? 24 : 16
            let memory = kind == .ti2v ? 32 : kind == .animate ? 48 : 64
            let presets = [17, 33, 49, 81].map {
                LocalVideoPreset(id: "480p-\($0)f", frames: $0, width: 832, height: 480, fps: fps,
                                 estimatedPeakMemoryGB: Double(memory - 4), isBenchmarked: false)
            }
            let summary: String = switch kind {
            case .diffusersText, .diffusersImage: ""
            case .animate: String(localized: "Animate a character image using motion from a video.")
            case .ti2v: String(localized: "Generate from a prompt and an optional first frame.")
            case .i2v: String(localized: "Animate a still image with a prompt.")
            case .t2v: String(localized: "Generate a video from a prompt.")
            }
            return LocalVideoModelDescriptor(
                id: name.lowercased(), displayName: name.replacingOccurrences(of: "-", with: " ")
                    .replacingOccurrences(of: "Wan2", with: "Wan 2"),
                summary: summary, repository: package.repository, revision: package.revision, files: package.files,
                presets: presets, defaultPresetID: presets[1].id, stepRange: 5...50, defaultSteps: kind == .animate ? 20 : 40,
                minimumMemoryGB: memory, recommendedMemoryGB: memory * 2, workerModelName: name,
                runtimeVersion: version, license: "Apache-2.0", pythonRuntime: kind)
        }
    }()

    static func directory(for installation: InstalledLocalModel) -> URL {
        installation.directory.appending(path: ".mlx")
    }

    func isPrepared(_ installation: InstalledLocalModel) -> Bool {
        let root = Self.directory(for: installation)
        guard workerScript != nil,
              FileManager.default.isExecutableFile(atPath: root.appending(path: "env/bin/python").path),
              isDiffusers || FileManager.default.fileExists(atPath: root.appending(path: "engines/mlx_video/models/wan_2/generate.py").path),
              !needsMotion || FileManager.default.fileExists(atPath: root.appending(path: "engines/engine/animate/pipeline.py").path),
              let data = try? Data(contentsOf: root.appending(path: "ready.json")),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.version == runtimeVersion, receipt.revision == installation.revision else { return false }
        return artifacts.allSatisfy { file in
            guard let bytes = receipt.sizes[file], bytes > 0 else { return false }
            return HuggingFaceDownloader.fileSize(root.appending(path: "converted/\(file)")) == bytes
        }
    }

    private struct Receipt: Codable {
        let version: String
        let revision: String
        let sizes: [String: Int64]
    }

    /// All package names, source revisions and commands come from the app.
    /// Neither the model folder nor the requesting agent supplies setup code.
    func prepare(_ installation: InstalledLocalModel, progress: @escaping @Sendable (String) -> Void) async throws {
        guard let script = workerScript,
              let dependencies = Bundle.main.url(forResource: isDiffusers ? "DiffusersDependencies" : "WanDependencies", withExtension: "txt") else {
            throw LocalVideoGenError.workerMissing
        }
        let root = Self.directory(for: installation)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let python = root.appending(path: "env/bin/python")
        let candidates = ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", NSHomeDirectory() + "/.local/bin/uv"]
        guard let uv = candidates.first(where: fm.isExecutableFile(atPath:)) else {
            throw LocalVideoGenError.workerFailed(String(localized: "Install uv on this Mac to set up the MLX Python environment."))
        }
        let marker = root.appending(path: "ready.json")
        if fm.fileExists(atPath: marker.path) { try fm.removeItem(at: marker) }
        let log = root.appending(path: "setup.log")
        try Data().write(to: log, options: .atomic)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        func run(_ executable: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = root
            process.standardOutput = output
            process.standardError = output
            process.standardInput = FileHandle.nullDevice
            process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin",
                                   "MPLCONFIGDIR": root.appending(path: "mpl").path, "HF_HUB_OFFLINE": "1"]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let detail = (try? String(contentsOf: log, encoding: .utf8))?.suffix(600) ?? ""
                throw LocalVideoGenError.workerFailed(String(detail))
            }
        }
        progress(String(localized: "Creating Python environment…"))
        try run(uv, ["--no-config", "venv", "--python", "3.12", "--clear", "env"])
        progress(String(localized: "Installing runtime dependencies…"))
        try run(uv, ["--no-config", "pip", "install", "--only-binary", ":all:", "--python", python.path, "-r", dependencies.path])
        progress(isDiffusers ? String(localized: "Loading the video pipeline and checking Metal…") : String(localized: "Converting weights and checking MLX…"))
        try run(python.path, ["-I", script.path, "prepare", rawValue])
        let sizes = Dictionary(uniqueKeysWithValues: artifacts.map {
            ($0, HuggingFaceDownloader.fileSize(root.appending(path: "converted/\($0)")))
        })
        guard sizes.values.allSatisfy({ $0 > 0 }) else { throw LocalVideoGenError.workerFailed(String(localized: "The converted MLX checkpoint is incomplete.")) }
        let receipt = Receipt(version: runtimeVersion, revision: installation.revision, sizes: sizes)
        try JSONEncoder().encode(receipt).write(to: root.appending(path: "ready.json"), options: .atomic)
    }
}
