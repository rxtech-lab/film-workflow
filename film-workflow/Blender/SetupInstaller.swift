import AppKit
import CoreServices
import CryptoKit
import Foundation
import ImageIO

nonisolated enum BlenderSetupError: LocalizedError, Equatable {
    case incompatible, diskSpace, checksum, invalidSignature, diskImage, render

    var errorDescription: String? {
        switch self {
        case .incompatible: String(localized: "Choose an official Apple Silicon build of Blender 4.5 or 5.x compatible with this Mac.")
        case .diskSpace: String(localized: "Free at least 2 GB of disk space, then retry the installation.")
        case .checksum: String(localized: "The download didn’t match Blender’s published checksum. Download it again.")
        case .invalidSignature: String(localized: "The app’s Blender Foundation signature could not be verified. Choose another copy or download Blender again.")
        case .diskImage: String(localized: "The Blender disk image couldn’t be mounted. Check available space and retry.")
        case .render: String(localized: "Blender did not complete the background test. Check macOS launch approval and retry.")
        }
    }
}

nonisolated enum BlenderReleaseCatalog {
    // https://download.blender.org/release/Blender5.3/blender-5.3.1.sha256
    static let version = "5.3.1"
    static let url = URL(string: "https://download.blender.org/release/Blender5.3/blender-5.3.1-macos-arm64.dmg")!
    static let bytes: Int64 = 359_925_342
    static let sha256 = "06033f8b57a87dc29cd93ad0046cb9b8aabfdcc7f03414bf31d652670da7288f"

    static var compatible: Bool {
        #if arch(arm64)
        ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 13, minorVersion: 0, patchVersion: 0))
        #else
        false
        #endif
    }

    static func supports(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({ $0.allSatisfy(\.isNumber) }),
              let major = UInt(parts[0]), let minor = UInt(parts[1]),
              parts.count == 2 || UInt(parts[2]) != nil else { return false }
        return (major == 4 && minor == 5) || major == 5
    }

    static func managedFolder(in applications: URL) -> URL {
        applications.appending(path: "Film Studio/Blender")
    }

    static func destination(in applications: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications")) -> URL {
        let folder = managedFolder(in: applications)
        var name = version
        // Reinstalling the same release must not touch its working copy.
        if FileManager.default.fileExists(atPath: folder.appending(path: name).path) {
            name += "-\(UUID().uuidString.prefix(8))"
        }
        return folder.appending(path: name).appending(path: "Blender.app")
    }
}

nonisolated enum BlenderSetupProgress: Sendable {
    case downloading(bytes: Int64, bytesPerSecond: Int64)
    case verifying(Double)
    case installing
    case testing
}

nonisolated private final class BlenderDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    let started = ProcessInfo.processInfo.systemUptime
    let destination: URL
    let events = AsyncThrowingStream<BlenderSetupProgress, Error>.makeStream()

    init(destination: URL) { self.destination = destination }

    func fetch(report: (BlenderSetupProgress) -> Void) async throws {
        try Task.checkCancellation()
        // A session delegate receives byte counts, unlike the async download convenience API.
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.downloadTask(with: BlenderReleaseCatalog.url).resume()
        for try await event in events.stream { report(event) }
        try Task.checkCancellation()
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten bytes: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard bytes <= BlenderReleaseCatalog.bytes else {
            events.continuation.finish(throwing: BlenderSetupError.checksum)
            downloadTask.cancel()
            return
        }
        // At most one update per MiB while the system streams the package to disk.
        let unit: Int64 = 1 << 20
        guard bytes / unit != (bytes - bytesWritten) / unit || bytes == BlenderReleaseCatalog.bytes else { return }
        let elapsed = max(0.01, ProcessInfo.processInfo.systemUptime - started)
        events.continuation.yield(.downloading(bytes: bytes, bytesPerSecond: Int64(Double(bytes) / elapsed)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https" else {
            events.continuation.finish(throwing: URLError(.badServerResponse))
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            events.continuation.finish(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        events.continuation.finish(throwing: error)
    }
}

nonisolated enum BlenderInstaller {
    static func verify(_ package: URL, progress: (Double) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: package)
        defer { try? handle.close() }
        var digest = SHA256()
        var received: Int64 = 0
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty {
            try Task.checkCancellation()
            received += Int64(data.count)
            digest.update(data: data)
            progress(Double(received) / Double(BlenderReleaseCatalog.bytes))
        }
        guard received == BlenderReleaseCatalog.bytes,
              digest.finalize().map({ String(format: "%02x", $0) }).joined() == BlenderReleaseCatalog.sha256
        else { throw BlenderSetupError.checksum }
    }

    @concurrent
    static func download(to destination: URL, report: @escaping @Sendable (BlenderSetupProgress) -> Void) async throws {
        try Task.checkCancellation()
        guard BlenderReleaseCatalog.compatible else { throw BlenderSetupError.incompatible }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let space = try home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = space.volumeAvailableCapacityForImportantUsage, available < 2_000_000_000 {
            throw BlenderSetupError.diskSpace
        }
        // A late URLSession callback must not recreate the package after cancellation.
        let directory = FileManager.default.temporaryDirectory.appending(path: "Blender-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let download = directory.appending(path: "Blender.dmg")
        try await BlenderDownload(destination: download).fetch(report: report)
        try verify(download) { report(.verifying($0)) }
        try Task.checkCancellation()
        report(.installing)
        try installVerifiedImage(download, at: destination)
    }

    @concurrent
    static func discardFailedInstall(at destination: URL) async {
        try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
    }

    private static func diskImage(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BlenderSetupError.diskImage }
    }

    private static func installVerifiedImage(_ image: URL, at destination: URL) throws {
        let files = FileManager.default
        let mount = files.temporaryDirectory.appending(path: "Blender-\(UUID().uuidString)")
        try diskImage(["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer { try? diskImage(["detach", mount.path]) }
        try Task.checkCancellation()
        let directory = destination.deletingLastPathComponent()
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Reserve an empty, unique version directory before taking ownership of cleanup.
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try files.copyItem(at: mount.appending(path: "Blender.app"), to: destination)
            // Preserve Gatekeeper approval even if URLSession didn't quarantine the disk image.
            let properties: [String: Any] = [
                kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload,
                kLSQuarantineDataURLKey as String: BlenderReleaseCatalog.url
            ]
            try (destination as NSURL).setResourceValue(properties, forKey: .quarantinePropertiesKey)
            guard try BlenderProvider.validate(destination).version == BlenderReleaseCatalog.version else {
                throw BlenderSetupError.incompatible
            }
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }

    @concurrent
    static func test(_ candidate: URL) async throws -> BlenderInstallation {
        try Task.checkCancellation()
        let installation = try BlenderProvider.validate(candidate, fullCheck: true)
        try Task.checkCancellation()
        let output = FileManager.default.temporaryDirectory.appending(path: "Blender-check-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: output) }
        let application = try await launchTest(installation, output: output)
        let deadline = ContinuousClock.now + .seconds(60)
        while !application.isTerminated {
            if Task.isCancelled || ContinuousClock.now >= deadline {
                application.terminate()
                try Task.checkCancellation()
                throw BlenderSetupError.render
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let source = CGImageSourceCreateWithURL(output as CFURL, nil),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, nil),
              frame.width == 16, frame.height == 16
        else { throw BlenderSetupError.render }
        return installation
    }

    @MainActor
    private static func launchTest(_ installation: BlenderInstallation, output: URL) async throws -> NSRunningApplication {
        let script = """
        import sys
        sys.dont_write_bytecode = True
        import bpy
        expected = tuple(map(int, sys.argv[-2].split('.')))
        assert bpy.app.version[:len(expected)] == expected
        s = bpy.context.scene
        s.render.engine = 'CYCLES'
        s.cycles.device = 'CPU'
        s.cycles.samples = 1
        s.cycles.use_denoising = False
        s.render.resolution_x = s.render.resolution_y = 16
        s.render.resolution_percentage = 100
        s.render.image_settings.file_format = 'PNG'
        s.render.filepath = sys.argv[-1]
        bpy.ops.render.render(write_still=True)
        """
        // LaunchServices presents normal macOS first-launch consent for downloaded apps.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = [
            "--background", "--factory-startup", "--disable-autoexec", "--offline-mode", "-noaudio",
            "--python-exit-code", "17", "--python-expr", script, "--", installation.version, output.path
        ]
        return try await NSWorkspace.shared.openApplication(at: installation.appURL, configuration: configuration)
    }
}
