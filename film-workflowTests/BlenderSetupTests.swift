import Foundation
import Testing

@testable import film_workflow

@Suite("Blender installation")
struct BlenderSetupTests {
    @Test("Only supported Blender releases are recommended")
    func releaseCatalog() {
        #expect(BlenderReleaseCatalog.supports(BlenderReleaseCatalog.version))
        #expect(BlenderReleaseCatalog.supports("4.5.0"))
        #expect(BlenderReleaseCatalog.supports("5.3.1"))
        for version in ["4.4.12", "4.6.0", "6.0", "5", "5..1", "5.+2", "5.0.beta", ""] {
            #expect(!BlenderReleaseCatalog.supports(version))
        }
        #expect(BlenderReleaseCatalog.url.host == "download.blender.org")
        #expect(BlenderReleaseCatalog.url.scheme == "https")
        #expect(BlenderReleaseCatalog.url.lastPathComponent == "blender-\(BlenderReleaseCatalog.version)-macos-arm64.dmg")
        #expect(BlenderReleaseCatalog.sha256.count == 64)
    }

    @Test("A replacement never reuses the active app's directory")
    func replacement() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = BlenderReleaseCatalog.destination(in: folder)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        let next = BlenderReleaseCatalog.destination(in: folder)
        #expect(first.deletingLastPathComponent() != next.deletingLastPathComponent())
        #expect(first.lastPathComponent == "Blender.app")
        #expect(next.lastPathComponent == first.lastPathComponent)
        #expect(FileManager.default.fileExists(atPath: first.path))
    }

    @Test("An interrupted download fails verification")
    func truncatedImage() throws {
        let image = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).dmg")
        defer { try? FileManager.default.removeItem(at: image) }
        try Data([0, 1, 2, 3]).write(to: image)
        var checked = 0.0
        #expect(throws: BlenderSetupError.checksum) {
            try BlenderInstaller.verify(image) { checked = $0 }
        }
        #expect(checked > 0 && checked < 1)
    }

    @Test("A manually selected Blender takes priority over the system installation",
          .enabled(if: (try? BlenderProvider.validate(URL(filePath: "/Applications/Blender.app"))) != nil,
                   "Requires a compatible, signed installation of Blender"))
    func selectedApplication() throws {
        let system = URL(filePath: "/Applications/Blender.app")
        let selected = FileManager.default.temporaryDirectory.appending(path: "Blender-\(UUID()).app")
        try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: system)
        defer { try? FileManager.default.removeItem(at: selected) }
        let chosen = try #require(BlenderProvider.discover(preferred: selected))
        #expect(chosen.appURL.path == selected.path)
        #expect(chosen.version == (try BlenderProvider.validate(system).version))
    }

    @Test("Cancellation before starting a download leaves no installation")
    func cancelDownload() async {
        let destination = BlenderReleaseCatalog.destination(in: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await BlenderInstaller.download(to: destination) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("Fallback discovery skips untested downloads and revalidates marked apps",
          .enabled(if: (try? BlenderProvider.validate(URL(filePath: "/Applications/Blender.app"))) != nil,
                   "Requires a compatible, signed installation of Blender"))
    func managedFallback() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        let app = BlenderReleaseCatalog.destination(in: folder)
        try files.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: app, withDestinationURL: URL(filePath: "/Applications/Blender.app"))
        #expect(BlenderProvider.discoverManaged(in: folder) == nil)
        try Data().write(to: BlenderProvider.readyMarker(for: app))
        let found = try #require(BlenderProvider.discoverManaged(in: folder))
        #expect(found.appURL.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path)
        let current = BlenderReleaseCatalog.managedFolder(in: folder)
        let legacy = folder.appending(path: "Film Studio/Blender")
        try files.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.moveItem(at: current, to: legacy)
        #expect(BlenderProvider.discoverManaged(in: folder) != nil)
        try files.moveItem(at: legacy, to: current)
        try files.removeItem(at: app)
        try files.createDirectory(at: app, withIntermediateDirectories: false)
        #expect(BlenderProvider.discoverManaged(in: folder) == nil)
    }

    @Test("Concurrent discovery shares one scan and an invalid choice keeps the current connection")
    @MainActor
    func failedSelection() async {
        let service = BlenderInstallationService.shared
        let first = service.refresh()
        #expect(service.refresh() == first)
        await first.value
        let before = service.installation
        let candidate = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).app")
        await #expect(throws: BlenderSetupError.incompatible) { try await service.connect(candidate) }
        #expect(service.installation == before)
    }
}
