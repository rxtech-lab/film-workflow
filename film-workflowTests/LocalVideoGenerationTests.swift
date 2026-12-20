import Foundation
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

    @Test func runtimeVersionMatchesWorker() {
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
