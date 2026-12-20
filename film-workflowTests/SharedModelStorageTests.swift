import Foundation
import Testing
@testable import film_workflow

@Suite("Shared model storage")
struct SharedModelStorageTests {
    @Test func migrationPreservesFilesAndConflicts() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let legacy = dir.appending(path: "legacy")
        let root = dir.appending(path: "shared")
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        let file = legacy.appending(path: "model.part")
        try Data("partial".utf8).write(to: file)
        let migrated = SharedModelStorage.directory("Video", legacy: legacy, under: root)
        #expect(migrated.path == root.appending(path: "Video").path)
        #expect(try Data(contentsOf: file) == Data("partial".utf8))
        #expect(SharedModelStorage.directory("Video", legacy: legacy, under: root).path == migrated.path)
        let conflict = dir.appending(path: "other")
        try fm.createDirectory(at: conflict, withIntermediateDirectories: true)
        #expect(SharedModelStorage.directory("Video", legacy: conflict, under: root) == conflict)
        #expect(try Data(contentsOf: file) == Data("partial".utf8))
    }

    @Test func reusesOnlyMatchingContentAndKeepsIndependentCopies() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appending(path: "LyricStudio/blobs/test")
        let dest = root.appending(path: "Video/model/weights.safetensors")
        try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data("weights".utf8)
        try bytes.write(to: source)
        let hash = try FileHasher.sha256(of: source)
        let miss = try await SharedModelStorage.reuse(sha256: String(repeating: "0", count: 64), size: 7, at: dest, under: root)
        #expect(!miss)
        let hit = try await SharedModelStorage.reuse(sha256: hash, size: 7, at: dest, under: root)
        #expect(hit)
        #expect(try Data(contentsOf: dest) == bytes)
        try Data("changed".utf8).write(to: dest)
        #expect(try Data(contentsOf: source) == bytes)
        try fm.removeItem(at: dest)
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test func cardsWithoutWeightsKeepMetadataAndReadme() throws {
        let data = Data(#"""
        {"id":"owner/model","sha":"1234567890123456789012345678901234567890","downloads":1250,
        "likes":36,"library_name":"diffusers","cardData":{"license":"apache-2.0"},
        "siblings":[{"rfilename":"Readme.md","size":42}]}
        """#.utf8)
        let card = try HuggingFaceCatalog.parseCard(data)
        #expect(card.package == nil)
        #expect(card.readmePath == "Readme.md")
        #expect(card.license == "apache-2.0")
        #expect(card.likes == 36 && card.downloads == 1250)
        #expect(card.contentURL.absoluteString == "https://huggingface.co/owner/model/resolve/1234567890123456789012345678901234567890/")
        #expect(throws: CatalogError.noWeights) { try HuggingFaceCatalog.parse(data) }
        let multiple = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: #""apache-2.0""#, with: #"["mit","apache-2.0"]"#)
        #expect(try HuggingFaceCatalog.parseCard(Data(multiple.utf8)).license == "mit, apache-2.0")
    }

    @Test func readmeStripsOnlyLeadingMetadata() {
        let markdown = "# Model\n\n---\n\n`Example`"
        #expect(HuggingFaceCatalog.readmeBody("---\r\nlicense: mit\r\n---\r\n" + markdown) == markdown)
        #expect(HuggingFaceCatalog.readmeBody(markdown) == markdown)
        #expect(HuggingFaceCatalog.readmeBody("---\nlicense: mit\n---") == nil)
        #expect(HuggingFaceCatalog.readmeBody("---\nUnclosed") == "---\nUnclosed")
    }

    @Test func transferSamplesUseLatestBytesAndResetAfterStallsOrRestarts() {
        let meter = TransferMeter(staged: 500, total: 1_000)
        #expect(meter.snapshot(at: 0).etaSeconds == nil)
        for bytes in 501...600 { meter.record(Int64(bytes), file: "one") }
        let progress = meter.snapshot(at: 0.5)
        #expect(progress.currentFile == "one" && progress.downloadedBytes == 600)
        #expect(progress.bytesPerSecond == 200)
        #expect(progress.etaSeconds == 2)
        #expect(meter.snapshot(at: 6).etaSeconds == nil)
        meter.record(650, file: "two")
        #expect(meter.snapshot(at: 7).etaSeconds == 7)
        meter.record(500, file: "two")
        #expect(meter.snapshot(at: 8).bytesPerSecond == nil)
        meter.record(1_000, file: "two")
        #expect(meter.snapshot(at: 9).etaSeconds == nil)
    }

    @Test func groupsGGUFShardsAndIncludesCompanions() throws {
        let names = ["q4-00001-of-00002.gguf", "q4-00002-of-00002.gguf", "q8.gguf", "mmproj.gguf", "config.json"]
        let files = names.map { LocalModelFile(path: $0, size: 1, sha256: String(repeating: "a", count: 64), component: .generator) }
        let package = HubModelPackage(repository: "owner/model", revision: String(repeating: "f", count: 40), files: files, task: nil)
        let choices = package.variants
        #expect(choices.count == 2)
        #expect(Set(choices.map(\.id)).count == 2)
        let split = try #require(choices.first { $0.variant == "q4.gguf" })
        #expect(split.files.map(\.path) == names.filter { $0 != "q8.gguf" })
    }

    @Test func rejectsUnsafePackagesAndPreservesAllShards() throws {
        let data = Data(#"""
        {"id":"owner/model","sha":"1234567890123456789012345678901234567890","siblings":[
          {"rfilename":"config.json","size":2,"blobId":"1234567890123456789012345678901234567890"},
          {"rfilename":"unet/1.safetensors","size":4,"lfs":{"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},
          {"rfilename":"unet/2.safetensors","size":5,"lfs":{"sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}},
          {"rfilename":"run.py","size":42}]}
        """#.utf8)
        let package = try HuggingFaceCatalog.parse(data)
        #expect(package.files.count == 3)
        #expect(package.downloadSize == 11)
        #expect(package.files[0].gitBlobID != nil)
        #expect(HuggingFaceCatalog.repositoryID("https://huggingface.co/owner/model") == package.repository)
        for bad in ["../weights", "/root", "a//b", "unet/1.safetensors", "UNET/2.safetensors", "unet", "x.part", ".film-studio-verified.json"] {
            let file = LocalModelFile(path: bad, size: 1, sha256: String(repeating: "c", count: 64), component: .generator)
            let invalid = HubModelPackage(repository: package.repository, revision: package.revision, files: package.files + [file], task: nil)
            #expect(throws: CatalogError.self) { try invalid.validate() }
        }
    }
}

@Suite("Model download lifecycle", .enabled(if: ProcessInfo.processInfo.environment["FILM_NETWORK_TESTS"] == "1"))
@MainActor
struct ModelDownloadLifecycleTests {
    @Test(.timeLimit(.minutes(3))) func downloadsChecksRepairsAndRemoves() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let package = try await HuggingFaceCatalog.package("hf-internal-testing/tiny-random-bert")
        let manager = LocalVideoModelManager(root: root)
        manager.isModelInUse = { _ in false }
        func waitForIdle() async throws {
            repeat { try await Task.sleep(for: .milliseconds(100)) } while manager.phase(for: package).isBusy
        }
        try manager.add(package)
        try await waitForIdle()
        guard case .ready(let install) = manager.phase(for: package) else {
            Issue.record("Installation failed: \(manager.phase(for: package))")
            return
        }
        #expect(LocalVideoModelManager(root: root).packages.count == 1)
        let first = try #require(package.files.first)
        try Data(repeating: 0, count: Int(first.size)).write(to: install.directory.appending(path: first.path))
        manager.verifyInstalled(package)
        try await waitForIdle()
        guard case .damaged = manager.phase(for: package) else {
            Issue.record("Checksum verification missed same-size corruption")
            return
        }
        manager.install(package)
        try await waitForIdle()
        guard case .ready = manager.phase(for: package) else {
            Issue.record("Repair failed")
            return
        }
        try manager.remove(package)
        #expect(LocalVideoModelManager(root: root).packages.isEmpty)
    }
}
