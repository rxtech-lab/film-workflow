import Foundation
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import film_workflow

@MainActor
@Suite("Models on this Mac")
struct LocalModelImportTests {
    let fm = FileManager.default
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var library: URL { root.appending(path: "Video") }
    let bytes = Data("weights".utf8)

    @discardableResult
    private func write(_ path: String, data: Data? = nil) throws -> URL {
        let url = root.appending(path: path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (data ?? bytes).write(to: url)
        return url
    }

    @Test func discoversIndexedModelsAndHubSnapshots() async throws {
        defer { try? fm.removeItem(at: root) }
        let weight = try write("RxCode/org__model/a.gguf")
        let hash = try FileHasher.sha256(of: weight)
        try write("RxCode/models.json", data: Data(#"{"installed":[{"repoID":"org/model","files":["a.gguf"]},{"repoID":"org/missing","files":["b.gguf"]}]}"#.utf8))
        try write("LyricStudio/blobs/" + hash)
        try write("LyricStudio/library.json", data: Data(#"[{"ref":{"repo":"org/lyrics"},"installed":true,"files":[{"path":"a.safetensors","size":7,"sha256":"\#(hash)"}]}]"#.utf8))
        let shared = try write("hub/blobs/ff/" + String(repeating: "f", count: 64))
        let blob = root.appending(path: "hub/models--org--hub/blobs/" + hash)
        try fm.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: blob, withDestinationURL: shared)
        let folder = root.appending(path: "hub/models--org--hub/snapshots/" + String(repeating: "a", count: 40))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folder.appending(path: "model.bin"), withDestinationURL: blob)
        let found = LocalModelSource.discover(root: root, hub: root.appending(path: "hub"))
        #expect(found.map(\.name) == ["org/hub", "org/lyrics", "org/model"])
        #expect(found.allSatisfy { $0.size == 7 })
        let hub = try #require(found.first)
        #expect(hub.files.first?.digest == hash)
        let manager = LocalVideoModelManager(root: library)
        try await manager.importModel(hub)
        let package = try #require(manager.packages.first)
        manager.isModelInUse = { _ in false }
        try manager.remove(package)
        #expect(try Data(contentsOf: shared) == bytes)
    }

    @Test func importPersistsAndDeletionPreservesOriginal() async throws {
        defer { try? fm.removeItem(at: root) }
        let original = try write("external/weights/a.safetensors")
        try write("external/config.json", data: Data("{}".utf8))
        try write("external/run.py")
        try write("external/x.gguf.part")
        let source = try LocalModelSource.folder(root.appending(path: "external"))
        let manager = LocalVideoModelManager(root: library)
        try await manager.importModel(source)
        let reloaded = LocalVideoModelManager(root: library)
        let model = try #require(reloaded.packages.first)
        #expect(model.importedFrom == "Finder")
        #expect(model.files.map(\.path) == ["config.json", "weights/a.safetensors"])
        let installed = try #require(reloaded.activeInstallation(model))
        let copy = installed.directory.appending(path: "weights/a.safetensors")
        #expect(try Data(contentsOf: copy) == bytes)
        await #expect(throws: LocalModelSource.Failure.self) { try await reloaded.importModel(source) }
        try Data("changed".utf8).write(to: copy)
        reloaded.verifyInstalled(model)
        while reloaded.phase(for: model).isBusy { try await Task.sleep(for: .milliseconds(10)) }
        guard case .damaged = reloaded.phase(for: model) else {
            Issue.record("Modified copy passed verification")
            return
        }
        reloaded.isModelInUse = { _ in true }
        #expect(throws: LocalModelDownloadError.modelInUse) { try reloaded.remove(model) }
        #expect(fm.fileExists(atPath: copy.path))
        reloaded.isModelInUse = { _ in false }
        try reloaded.remove(model)
        #expect(LocalVideoModelManager(root: library).packages.isEmpty)
        #expect(!fm.fileExists(atPath: copy.path))
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test func refusesUnsafePathsAndCorruption() async throws {
        defer { try? fm.removeItem(at: root) }
        let outside = try write("other/weights.bin")
        let folder = root.appending(path: "external")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folder.appending(path: "escape.bin"), withDestinationURL: outside)
        #expect(throws: LocalModelSource.Failure.self) { try LocalModelSource.folder(folder) }
        let file = LocalModelSource.File(path: "weights.bin", url: outside, size: 7, digest: String(repeating: "a", count: 64))
        let source = try LocalModelSource(name: "org/video", provider: "Test", files: [file])
        let manager = LocalVideoModelManager(root: library)
        await #expect(throws: LocalModelSource.Failure.self) { try await manager.importModel(source) }
        #expect(try fm.contentsOfDirectory(atPath: library.path).isEmpty)
        #expect(try Data(contentsOf: outside) == bytes)
    }

    @Test func onlyVerifiedCatalogWeightsBecomeRenderable() async throws {
        defer { try? fm.removeItem(at: root) }
        let url = try write("external/model.safetensors")
        let file = LocalModelFile(path: "model.safetensors", size: 7, sha256: try FileHasher.sha256(of: url), component: .generator)
        let video = LocalVideoModelDescriptor(
            id: "test", displayName: "Test", summary: "", repository: "org/test",
            revision: String(repeating: "a", count: 40), files: [file], presets: [], defaultPresetID: "",
            stepRange: 1...1, defaultSteps: 1, minimumMemoryGB: 1, recommendedMemoryGB: 1,
            workerModelName: "test", runtimeVersion: "test", license: "test")
        let source = try LocalModelSource(name: "Folder", provider: "Finder", files: [
            .init(path: file.path, url: url, size: 7, digest: nil)
        ], catalog: [video])
        let manager = LocalVideoModelManager(root: library)
        manager.isModelInUse = { _ in false }
        try Data("changed".utf8).write(to: url)
        await #expect(throws: LocalModelSource.Failure.self) { try await manager.importModel(source) }
        #expect(manager.readyInstallation(for: video) == nil)
        try bytes.write(to: url)
        try await manager.importModel(source)
        let installation = try #require(manager.readyInstallation(for: video))
        #expect(installation.revision == video.revision)
        #expect(try Data(contentsOf: installation.directory.appending(path: file.path)) == bytes)
        #expect(manager.packages.isEmpty)
    }

    @Test func pausedDownloadCanBeDeleted() throws {
        defer { try? fm.removeItem(at: root) }
        let model = LocalVideoModelCatalog.defaultModel
        let part = try write("Video/\(model.id)/staging/\(model.revision)/config.json.part")
        let manager = LocalVideoModelManager(root: library)
        manager.isModelInUse = { _ in false }
        #expect(manager.isPaused(model))
        try manager.remove(model)
        #expect(!fm.fileExists(atPath: part.path))
        #expect(manager.phase(for: model) == .notInstalled)
    }
}

extension LocalModelImportTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MODEL_SCREENSHOTS"] != nil))
    func reviewModelWindows() async throws {
        defer { try? fm.removeItem(at: root) }
        let destination = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MODEL_SCREENSHOTS"]))
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try write("external/weights.gguf", data: Data(count: 1_200_000))
        let manager = LocalVideoModelManager(root: library)
        let source = try LocalModelSource.folder(root.appending(path: "external"), name: "Example · Q4", provider: "RxCode")
        try await manager.importModel(source)

        func capture(_ view: some View, name: String, title: String, size: NSSize) async throws {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = title
            window.contentView = NSHostingView(rootView: view)
            window.setContentSize(size)
            window.center()
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(900))
            let content = try await SCShareableContent.currentProcess
            let target = try #require(content.windows.first { $0.windowID == window.windowNumber })
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * 2)
            config.height = Int(window.frame.height * 2)
            config.ignoreShadowsSingleWindow = true
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
            let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try data.write(to: destination.appending(path: name + ".png"))
        }
        try await capture(LocalModelManagerView(manager: manager), name: "local-models", title: "Models",
                          size: NSSize(width: 560, height: 620))
        try await capture(LocalModelImportSheet(manager: manager, onImport: { _ in }), name: "import-models", title: "Models on This Mac",
                          size: NSSize(width: 620, height: 470))
    }
}
