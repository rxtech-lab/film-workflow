import Foundation
import MLXVideoProtocol
import Synchronization
import Testing
@testable import film_workflow

@Suite("Local video model catalog")
struct LocalVideoModelCatalogTests {
    let model = LocalVideoModelCatalog.wan21T2V13B

    @Test func filesArePinnedAndUnique() {
        #expect(model.revision.count == 40)
        #expect(Set(model.files.map(\.path)).count == model.files.count)
        for file in model.files {
            #expect(file.size > 0, "\(file.path)")
            #expect(file.sha256.count == 64 && file.sha256.allSatisfy(\.isHexDigit), "\(file.path)")
            let url = model.downloadURL(for: file)
            #expect(url.scheme == "https")
            #expect(LocalVideoModelCatalog.isAllowedDownloadHost(url.host))
            #expect(url.path.contains("/resolve/\(model.revision)/"))
        }
        #expect(model.downloadSize == model.files.reduce(0) { $0 + $1.size })
        #expect(model.requiredStorage >= model.downloadSize)
    }

    @Test func workerFilesAreInTheCatalog() {
        // Everything WanPipeline opens must be downloaded and verified.
        let paths = Set(model.files.map(\.path))
        for required in ["config.json", "diffusion_pytorch_model.safetensors", "models_t5_umt5-xxl-enc-bf16.pth",
                         "Wan2.1_VAE.pth", "google/umt5-xxl/tokenizer.json"] {
            #expect(paths.contains(required), "\(required)")
        }
    }

    @Test func presetsAreRenderable() {
        #expect(model.preset(id: model.defaultPresetID) != nil)
        for preset in model.presets {
            #expect((preset.frames - 1) % 4 == 0, "\(preset.id): frames must be 4n+1")
            #expect(preset.width % 16 == 0 && preset.height % 16 == 0, "\(preset.id)")
            #expect(preset.fps == 16)
        }
        #expect(model.stepRange.contains(model.defaultSteps))
    }

    @Test func downloadHostsAreRestricted() {
        #expect(LocalVideoModelCatalog.isAllowedDownloadHost("huggingface.co"))
        #expect(LocalVideoModelCatalog.isAllowedDownloadHost("cas-bridge.xethub.hf.co"))
        #expect(LocalVideoModelCatalog.isAllowedDownloadHost("cdn-lfs.huggingface.co"))
        #expect(!LocalVideoModelCatalog.isAllowedDownloadHost("evilhuggingface.co"))
        #expect(!LocalVideoModelCatalog.isAllowedDownloadHost("huggingface.co.example.com"))
        #expect(!LocalVideoModelCatalog.isAllowedDownloadHost(nil))
    }

    @MainActor @Test func runtimeVersionMatchesWorker() {
        #expect(model.runtimeVersion == LocalVideoModelCatalog.runtimeVersion)
        #expect(LocalVideoModelCatalog.resolved(id: "unknown").id == LocalVideoModelCatalog.defaultModel.id)
    }

    @Test func parsesContentRange() {
        #expect(HuggingFaceDownloader.rangeStart("bytes 100-199/1000") == 100)
        #expect(HuggingFaceDownloader.rangeStart("bytes 0-9/10") == 0)
        #expect(HuggingFaceDownloader.rangeStart(nil) == nil)
        #expect(HuggingFaceDownloader.rangeStart("garbage") == nil)
    }
}

@Suite("Local video project settings")
@MainActor
struct LocalVideoSettingsTests {
    @Test func newProjectsStayOnTheCloud() {
        let project = VideoGenProject(name: "Test")
        #expect(project.generationLocationEnum == .cloud)
        #expect(project.localRenderRecord == nil)
    }

    @Test func clampRepairsOutOfRangeValues() {
        let project = VideoGenProject(name: "Test")
        project.localModelID = "no-such-model"
        project.localPresetID = "8k-900f"
        project.localSampleSteps = 500
        project.localSeed = -4
        LocalVideoSettings.clamp(project)
        let model = LocalVideoModelCatalog.defaultModel
        #expect(project.localModelID == model.id)
        #expect(project.localPresetID == model.defaultPresetID)
        #expect(project.localSampleSteps == model.stepRange.upperBound)
        #expect(project.localSeed == 0)
        #expect(LocalVideoSettings.preset(for: project).id == model.defaultPresetID)

        project.localSampleSteps = 1
        LocalVideoSettings.clamp(project)
        #expect(project.localSampleSteps == model.stepRange.lowerBound)
    }

    @Test func renderRecordRoundTrips() {
        let project = VideoGenProject(name: "Test")
        let record = LocalRenderRecord(jobID: "job", prompt: "a fox", modelID: "wan", modelRevision: "rev",
                                       presetID: "480p-33f", steps: 30, seed: 7, startedAt: Date(timeIntervalSince1970: 1000),
                                       importedVideoPath: nil, importedThumbnailPath: nil, failureMessage: "boom")
        project.localRenderRecord = record
        #expect(project.localRenderRecord == record)
        project.localRenderRecord = nil
        #expect(project.localRenderRecordData == nil)
    }
}

@Suite("Local video encoding")
struct LocalVideoEncoderTests {
    @Test func encodesAndValidatesRawFrames() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("local-video-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let width = 128, height = 96, count = 17, fps = 16
        var bytes = Data(capacity: width * height * 3 * count)
        for frame in 0 ..< count {
            for y in 0 ..< height {
                for x in 0 ..< width {
                    bytes.append(UInt8((x * 2 + frame * 8) & 0xFF))
                    bytes.append(UInt8((y * 2) & 0xFF))
                    bytes.append(UInt8((frame * 15) & 0xFF))
                }
            }
        }
        let raw = directory.appendingPathComponent("frames.rgb")
        try bytes.write(to: raw)
        let output = directory.appendingPathComponent("out.mp4")
        try await LocalVideoEncoder.encode(
            LocalRenderFrames(url: raw, count: count, width: width, height: height, fps: fps), to: output)
        try await LocalVideoEncoder.validate(output, expecting: .init(width: width, height: height, fps: fps, frames: count))

        await #expect(throws: (any Error).self) {
            try await LocalVideoEncoder.validate(output, expecting: .init(width: 64, height: height, fps: fps, frames: count))
        }
    }

    @Test func rejectsTruncatedFrameFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("local-video-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = directory.appendingPathComponent("frames.rgb")
        try Data(count: 64 * 64 * 3 * 2).write(to: raw)
        await #expect(throws: (any Error).self) {
            try await LocalVideoEncoder.encode(
                LocalRenderFrames(url: raw, count: 5, width: 64, height: 64, fps: 16),
                to: directory.appendingPathComponent("out.mp4"))
        }
    }
}

/// Talks to Hugging Face, so it only runs with `FILM_NETWORK_TESTS=1`.
@Suite("Hugging Face downloads", .enabled(if: ProcessInfo.processInfo.environment["FILM_NETWORK_TESTS"] == "1"))
struct HuggingFaceDownloaderNetworkTests {
    @Test func downloadsAndResumesAPinnedLFSFile() async throws {
        let model = LocalVideoModelCatalog.wan21T2V13B
        // A small LFS file: served through the CDN redirect like the big ones.
        let file = try #require(model.files.first { $0.path == "google/umt5-xxl/spiece.model" })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hf-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let part = directory.appendingPathComponent("spiece.model.part")
        let downloader = HuggingFaceDownloader()

        try await downloader.download(model.downloadURL(for: file), to: part, expectedSize: file.size) { _ in }
        #expect(HuggingFaceDownloader.fileSize(part) == file.size)
        #expect(try FileHasher.sha256(of: part) == file.sha256)

        // Drop the second half and resume with a Range request.
        let handle = try FileHandle(forWritingTo: part)
        try handle.truncate(atOffset: UInt64(file.size / 2))
        try handle.close()
        let reports = Mutex<[Int64]>([])
        try await downloader.download(model.downloadURL(for: file), to: part, expectedSize: file.size) { bytes in
            reports.withLock { $0.append(bytes) }
        }
        #expect(reports.withLock { $0.first } == file.size / 2)
        #expect(try FileHasher.sha256(of: part) == file.sha256)
    }
}

@Suite("Wan 2.2 runtime")
@MainActor
struct PythonVideoRuntimeTests {
    @Test func curatedDownloadsIncludeAllShardsAndPoseData() throws {
        #expect(PythonVideoRuntime.models.count == 4)
        #expect(PythonVideoRuntime.script != nil)
        #expect(Bundle.main.url(forResource: "WanDependencies", withExtension: "txt") != nil)
        for model in PythonVideoRuntime.models {
            let runtime = try #require(model.pythonRuntime)
            let names = Set(model.files.map(\.path))
            #expect(names.contains("google/umt5-xxl/tokenizer.json"))
            #expect(names.contains("models_t5_umt5-xxl-enc-bf16.pth"))
            #expect(names.contains(runtime == .ti2v ? "Wan2.2_VAE.pth" : "Wan2.1_VAE.pth"))
            #expect(names.filter { $0.hasSuffix(".safetensors") }.count == (runtime == .ti2v ? 3 : runtime == .animate ? 4 : 12))
            if runtime == .animate {
                #expect(names.contains("process_checkpoint/pose2d/vitpose_h_wholebody.onnx/end2end.onnx"))
                #expect(names.contains("process_checkpoint/det/yolov10m.onnx"))
                #expect(names.count == 408)
            }
            let json = """
            {"id":"\(model.repository)","sha":"\(model.revision)","siblings":[{"rfilename":".msc","size":10}]}
            """
            #expect(try HuggingFaceCatalog.parse(Data(json.utf8)).files == model.files)
            #expect(model.requiredStorage > model.downloadSize + runtime.setupBytes)
        }
    }

    @Test func requiresCompleteConversionForThisRevision() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try #require(PythonVideoRuntime.models.first { $0.pythonRuntime == .animate })
        let runtime = try #require(model.pythonRuntime)
        let installation = InstalledLocalModel(modelID: model.id, revision: model.revision,
                                               runtimeVersion: model.runtimeVersion, installedAt: Date(), directory: root)
        let directory = PythonVideoRuntime.directory(for: installation)
        func write(_ path: String, data: Data = Data([1])) throws {
            let url = directory.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try write("env/bin/python")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.appending(path: "env/bin/python").path)
        try write("engines/mlx_video/models/wan_2/generate.py")
        try write("engines/engine/animate/pipeline.py")
        for file in runtime.artifacts { try write("converted/" + file) }
        #expect(!runtime.isPrepared(installation))
        let sizes = Dictionary(uniqueKeysWithValues: runtime.artifacts.map { ($0, 1) })
        for revision in ["outdated", model.revision] {
            let receipt: [String: Any] = ["revision": revision, "version": model.runtimeVersion, "sizes": sizes]
            try write("ready.json", data: JSONSerialization.data(withJSONObject: receipt))
            #expect(runtime.isPrepared(installation) == (revision == model.revision))
        }
        try write("converted/animate_dit.safetensors", data: Data())
        #expect(!runtime.isPrepared(installation))
    }

    @Test func refusesSetupBeforeDownload() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = LocalVideoModelManager(root: root)
        let model = try #require(PythonVideoRuntime.models.first)
        #expect(throws: LocalVideoGenError.self) { try manager.configureRuntime(model) }
        #expect(manager.readyInstallation(for: model) == nil)
        #expect(manager.configuringID == nil)
        #expect(MCPModelHandlers.canHandle("video_mlx_setup"))
    }

    @Test func setupStatusWorksWithoutAFilm() async throws {
        let response = try await MCPToolRegistry.invoke(name: "video_mlx_setup", arguments: [:], container: nil)
        let content = try #require(response["structuredContent"] as? [String: Any])
        let models = try #require(content["models"] as? [[String: Any]])
        #expect(models.count >= LocalVideoModelCatalog.bundled.count)
        let animate = try #require(models.first { $0["id"] as? String == "wan2.2-animate-14b" })
        #expect(animate["requiresDrivingVideo"] as? Bool == true)
        #expect(animate["requiresImage"] as? Bool == true)
        await #expect(throws: MCPToolError.self) {
            _ = try await MCPToolRegistry.invoke(name: "video_mlx_setup", arguments: ["action": "setup", "model_id": "unknown"], container: nil)
        }
    }

    @Test func rejectsMissingOrEscapingMedia() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = ProjectStorage(packageURL: root)
        let path = try storage.saveImage(Data([1]))
        #expect(try VideoGenerationService.localInput(path, required: true, storage: storage) != nil)
        #expect(try VideoGenerationService.localInput(nil, required: false, storage: storage) == nil)
        #expect(throws: LocalVideoGenError.self) { try VideoGenerationService.localInput(nil, required: true, storage: storage) }
        try Data([2]).write(to: root.appending(path: "secret"))
        #expect(throws: LocalVideoGenError.self) {
            try VideoGenerationService.localInput("Media/../secret", required: true, storage: storage)
        }
    }
}

@MainActor
@Suite("Hugging Face video discovery")
struct HubVideoModelTests {
    let paths = ["model_index.json", "scheduler/scheduler_config.json", "vae/config.json",
                 "vae/diffusion_pytorch_model.safetensors", "transformer/config.json",
                 "transformer/model-00001-of-00002.safetensors", "transformer/model-00002-of-00002.safetensors",
                 "tokenizer/tokenizer.json", "text_encoder/model.safetensors"]

    func package(_ paths: [String], task: String, revision: Character = "a") throws -> HubModelPackage {
        let files = paths.map { ["rfilename": $0, "size": 8, "blobId": String(repeating: "b", count: 40)] as [String: Any] }
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "new-publisher/arbitrary-video", "sha": String(repeating: revision, count: 40),
            "pipeline_tag": task, "siblings": files, "cardData": ["license": "mit"]
        ])
        return try HuggingFaceCatalog.parse(data)
    }

    @Test func detectsNewRepositoriesByContents() throws {
        let first = try package(paths, task: "text-to-video")
        let video = try #require(first.videoModel)
        #expect(video.id == first.id)
        #expect(video.files.count == paths.count)
        #expect(video.license == "mit")
        #expect(video.pythonRuntime == .diffusersText)
        #expect(video.pythonRuntime?.workerScript != nil)
        #expect(Bundle.main.url(forResource: "DiffusersDependencies", withExtension: "txt") != nil)
        let second = try package(paths, task: "image-to-video", revision: "f")
        #expect(second.videoModel?.pythonRuntime?.requiresImage == true)
        #expect(second.videoModel?.id != video.id)
        #expect(try package(paths, task: "text-to-image").videoModel == nil)
        #expect(try package(paths.filter { !$0.contains("00002-of") }, task: "text-to-video").videoModel == nil)
        #expect(try package(["adapter.safetensors"], task: "image-to-video").videoModel == nil)
    }

    @Test func compatibleFineTuneNeedsVerifiedAuxiliaryFiles() throws {
        let template = try #require(PythonVideoRuntime.models.first { $0.pythonRuntime == .ti2v })
        func fork(replacing suffix: String) -> HubModelPackage {
            let files = template.files.map { file in
                file.path.hasSuffix(suffix) ? LocalModelFile(path: file.path, size: file.size,
                    sha256: String(repeating: "b", count: 64), component: file.component) : file
            }
            return HubModelPackage(repository: "artist/fine-tune", revision: String(repeating: "a", count: 40),
                                   files: files, task: nil)
        }
        #expect(fork(replacing: ".safetensors").videoModel?.pythonRuntime == .ti2v)
        #expect(fork(replacing: ".pth").videoModel == nil)
    }

    @Test func importedPipelineSurvivesRefreshAndRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "source")
        for path in paths {
            let url = folder.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"_class_name":"ExampleImageToVideoPipeline"}"#.utf8).write(to: url)
        }
        let source = try LocalModelSource.folder(folder)
        let manager = LocalVideoModelManager(root: root.appending(path: "models"))
        try await manager.importModel(source)
        let video = try #require(manager.discoveredModels.first)
        #expect(video.pythonRuntime == .diffusersImage)
        #expect(manager.setupRequired(video))
        #expect(manager.readyInstallation(for: video) == nil)
        manager.refresh()
        #expect(manager.videoModels.contains(video))
        try manager.remove(video)
        manager.refresh()
        #expect(manager.discoveredModels.isEmpty)
    }

    @Test func parsesOnlyHubPagination() {
        let link = #"<https://huggingface.co/api/models?cursor=next%3D>; rel="next""#
        #expect(HuggingFaceCatalog.nextCursor(link) == "next=")
        #expect(HuggingFaceCatalog.nextCursor(link.replacingOccurrences(of: "huggingface.co", with: "other.example")) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FILM_NETWORK_TESTS"] == "1"))
    func liveCatalog() async throws {
        let categories = try await HuggingFaceCatalog.categories()
        #expect(categories.contains { $0.id == "text-to-video" })
        let first = try await HuggingFaceCatalog.search("", task: "text-to-video")
        let cursor = try #require(first.cursor)
        let second = try await HuggingFaceCatalog.search("", task: "text-to-video", cursor: cursor)
        #expect(!second.models.isEmpty && first.models != second.models)
        let video = try await HuggingFaceCatalog.package("Wan-AI/Wan2.1-T2V-1.3B-Diffusers")
        #expect(video.videoModel?.pythonRuntime == .diffusersText)
    }
}

extension HubVideoModelTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FILM_TINY_DIFFUSERS_FIXTURE"] != nil))
    func runsTinyLocalVideoPipeline() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["FILM_TINY_DIFFUSERS_FIXTURE"])
        let source = try LocalModelSource.folder(URL(fileURLWithPath: folder))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = LocalVideoModelManager(root: root)
        try await manager.importModel(source)
        let model = try #require(manager.discoveredModels.first)
        #expect(model.pythonRuntime == .diffusersText)
        try manager.configureRuntime(model)
        while manager.configuringID != nil { try await Task.sleep(for: .milliseconds(100)) }
        let installed = try #require(manager.readyInstallation(for: model), "\(manager.setupFailures)")
        let request = MLXVideoRequest(jobID: "test", modelName: model.workerModelName,
            modelDirectory: installed.directory.path, prompt: "video", width: 32, height: 32, frames: 5,
            steps: 2, seed: 123, outputDirectory: root.path, parentPID: ProcessInfo.processInfo.processIdentifier)
        let frames = try await MLXVideoRenderer().run(request, jobDirectory: root, runtime: model.pythonRuntime) { _ in }
        #expect(frames.count == 5)
        #expect(HuggingFaceDownloader.fileSize(frames.url) == 5 * 32 * 32 * 3)
    }
}
