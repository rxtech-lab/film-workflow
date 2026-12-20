import Foundation
import MLXVideoProtocol

/// What a downloaded file is for. Shown when a component is missing or
/// damaged so Repair can say what it is fixing.
nonisolated enum LocalModelComponent: String, Codable, Sendable {
    case generator
    case textEncoder
    case tokenizer
    case decoder
    case configuration
    case license

    var displayName: String {
        switch self {
        case .generator: return String(localized: "Generation model")
        case .textEncoder: return String(localized: "Text encoder")
        case .tokenizer: return String(localized: "Tokenizer")
        case .decoder: return String(localized: "Video decoder")
        case .configuration: return String(localized: "Configuration")
        case .license: return String(localized: "License")
        }
    }
}

/// Required file pinned by size and either an LFS SHA-256 or a Git blob ID.
nonisolated struct LocalModelFile: Codable, Hashable, Sendable {
    /// Path inside the repository, and inside the install directory.
    let path: String
    let size: Int64
    let sha256: String
    let component: LocalModelComponent
    var gitBlobID: String? = nil
    var digest: String { gitBlobID ?? sha256 }
}

nonisolated protocol ModelPackage: Sendable {
    var id: String { get }
    var displayName: String { get }
    var repository: String { get }
    var revision: String { get }
    var files: [LocalModelFile] { get }
    var runtimeVersion: String { get }
}

nonisolated extension ModelPackage {
    var downloadSize: Int64 { files.reduce(0) { $0 + $1.size } }

    func downloadURL(for file: LocalModelFile) -> URL {
        URL(string: "https://huggingface.co")!.appending(path: repository)
            .appending(path: "resolve").appending(component: revision).appending(path: file.path)
    }
}

/// A bundled or discovered checkpoint with a compatible worker and render settings.
nonisolated struct LocalVideoModelDescriptor: Identifiable, Hashable, ModelPackage {
    let id: String
    let displayName: String
    let summary: String
    /// Hugging Face `owner/name`.
    let repository: String
    /// Full commit SHA. Downloads resolve this exact revision.
    let revision: String
    let files: [LocalModelFile]
    let presets: [LocalVideoPreset]
    let defaultPresetID: String
    let stepRange: ClosedRange<Int>
    let defaultSteps: Int
    /// Memory below which local generation is refused outright.
    let minimumMemoryGB: Int
    /// Memory at which every preset is expected to fit with the editor open.
    let recommendedMemoryGB: Int
    /// The worker's `--model` name in the pinned Wan implementation.
    let workerModelName: String
    /// Worker runtime the model was validated against. A bundled worker that
    /// reports a different version is treated as incompatible.
    let runtimeVersion: String
    let license: String
    var pythonRuntime: PythonVideoRuntime? = nil


    /// Download plus a margin for the staging copy of the largest file while
    /// an update is verified.
    var requiredStorage: Int64 {
        downloadSize + (pythonRuntime?.setupBytes ?? 0) + (files.map(\.size).max() ?? 0) / 10
    }

    var defaultPreset: LocalVideoPreset {
        presets.first { $0.id == defaultPresetID } ?? presets[0]
    }

    func preset(id: String) -> LocalVideoPreset? { presets.first { $0.id == id } }

}

nonisolated enum LocalVideoModelCatalog {
    /// Bumped whenever the bundled worker or its pinned dependencies change.
    static var runtimeVersion: String { MLXVideoWorkerInfo.runtimeVersion }

    static let wan21T2V13B = LocalVideoModelDescriptor(
        id: "wan2.1-t2v-1.3b",
        displayName: "Wan 2.1 T2V 1.3B",
        summary: String(localized: "Text to video at 832 × 480. Silent clips, 16 fps."),
        repository: "Wan-AI/Wan2.1-T2V-1.3B",
        revision: "37ec512624d61f7aa208f7ea8140a131f93afc9a",
        files: [
            LocalModelFile(path: "config.json", size: 249,
                           sha256: "ab37994c43740513f94b3ba6233a784035a67b43c8cde83c8f31aa90468c67ce",
                           component: .configuration),
            LocalModelFile(path: "LICENSE.txt", size: 11_357,
                           sha256: "c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4",
                           component: .license),
            LocalModelFile(path: "diffusion_pytorch_model.safetensors", size: 5_676_070_424,
                           sha256: "96b6b242ca1c2f24e9d02cd6596066fab6d310e2d7538f33ae267cb18d957e8f",
                           component: .generator),
            LocalModelFile(path: "models_t5_umt5-xxl-enc-bf16.pth", size: 11_361_920_418,
                           sha256: "7cace0da2b446bbbbc57d031ab6cf163a3d59b366da94e5afe36745b746fd81d",
                           component: .textEncoder),
            LocalModelFile(path: "Wan2.1_VAE.pth", size: 507_609_880,
                           sha256: "38071ab59bd94681c686fa51d75a1968f64e470262043be31f7a094e442fd981",
                           component: .decoder),
            LocalModelFile(path: "google/umt5-xxl/tokenizer.json", size: 16_837_417,
                           sha256: "6e197b4d3dbd71da14b4eb255f4fa91c9c1f2068b20a2de2472967ca3d22602b",
                           component: .tokenizer),
            LocalModelFile(path: "google/umt5-xxl/spiece.model", size: 4_548_313,
                           sha256: "e3909a67b780650b35cf529ac782ad2b6b26e6d1f849d3fbb6a872905f452458",
                           component: .tokenizer),
            LocalModelFile(path: "google/umt5-xxl/tokenizer_config.json", size: 61_728,
                           sha256: "ed9a3a8b0faa71a70a32847e0435fe036e6e112d4df4edb7bb48a921e344dc05",
                           component: .tokenizer),
            LocalModelFile(path: "google/umt5-xxl/special_tokens_map.json", size: 6_623,
                           sha256: "7b8a9f5040adb67b5805abdfd42c1f8d0f3d0e711f10726580eb3789cd0ad61d",
                           component: .tokenizer),
        ],
        // Peak memory of the worker. Measured at 11.2 GB for 17 frames with
        // previews on; the VAE decode sets that floor whatever the length, and
        // longer clips add DiT activations and the assembled output. Only
        // measured on a 128 GB Mac so far, so none count as benchmarked.
        presets: [
            LocalVideoPreset(id: "480p-17f", frames: 17, width: 832, height: 480, fps: 16,
                             estimatedPeakMemoryGB: 11.5, isBenchmarked: false),
            LocalVideoPreset(id: "480p-33f", frames: 33, width: 832, height: 480, fps: 16,
                             estimatedPeakMemoryGB: 12, isBenchmarked: false),
            LocalVideoPreset(id: "480p-49f", frames: 49, width: 832, height: 480, fps: 16,
                             estimatedPeakMemoryGB: 12.5, isBenchmarked: false),
            LocalVideoPreset(id: "480p-81f", frames: 81, width: 832, height: 480, fps: 16,
                             estimatedPeakMemoryGB: 13.5, isBenchmarked: false),
        ],
        defaultPresetID: "480p-33f",
        stepRange: 10...50,
        defaultSteps: 30,
        minimumMemoryGB: 16,
        recommendedMemoryGB: 32,
        workerModelName: "t2v-1.3B",
        runtimeVersion: runtimeVersion,
        license: "Apache-2.0"
    )

    static let bundled: [LocalVideoModelDescriptor] = [wan21T2V13B] + PythonVideoRuntime.models
    @MainActor static var all: [LocalVideoModelDescriptor] { LocalVideoModelManager.shared.videoModels }
    static let defaultModel = wan21T2V13B

    @MainActor static func model(id: String) -> LocalVideoModelDescriptor? {
        all.first { $0.id == id }
    }

    /// The model a project's local settings refer to, falling back to the
    /// default for an empty or retired id.
    @MainActor static func resolved(id: String) -> LocalVideoModelDescriptor {
        model(id: id) ?? defaultModel
    }

    /// Hosts the downloader may follow redirects to. Hugging Face serves LFS
    /// files from its own CDN and Xet storage; nothing else is accepted.
    static func isAllowedDownloadHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        let roots = ["huggingface.co", "hf.co"]
        return roots.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

/// Keeps a project's local settings inside what the selected model supports.
/// The counterpart of `VeoModelFamily.clamp`, which only touches cloud fields.
@MainActor
enum LocalVideoSettings {
    static func clamp(_ project: VideoGenProject) {
        let model = LocalVideoModelCatalog.resolved(id: project.localModelID)
        if project.localModelID != model.id {
            // A film can be reopened on a different Mac or while a model is removed.
            if project.localModelID.hasPrefix("hf-") || project.localModelID.hasPrefix("local-") { return }
            project.localModelID = model.id
        }
        if model.preset(id: project.localPresetID) == nil { project.localPresetID = model.defaultPresetID }
        let steps = min(max(project.localSampleSteps, model.stepRange.lowerBound), model.stepRange.upperBound)
        if steps != project.localSampleSteps { project.localSampleSteps = steps }
        if project.localSeed < 0 { project.localSeed = 0 }
    }

    static func preset(for project: VideoGenProject) -> LocalVideoPreset {
        let model = LocalVideoModelCatalog.resolved(id: project.localModelID)
        return model.preset(id: project.localPresetID) ?? model.defaultPreset
    }
}
