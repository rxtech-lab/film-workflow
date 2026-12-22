import Darwin
import Foundation
import SwiftData

/// Durable capture spool outside the film and outside the disposable editor
/// projection. Each recorder or recovery pass leases one operation. A crash
/// releases the lease without deleting the media.
@MainActor
final class RecordingCapture {
    let directory: URL
    let operationID: UUID
    private let lease: FileHandle
    private static let leaseName = ".capture.lock"

    private static func root(_ document: ProjectDocument, under base: URL?) throws -> URL {
        let manager = FileManager.default
        let support = try base ?? manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)
        var info = stat()
        guard stat(document.packageURL.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let volume = try document.packageURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        // A duplicate package keeps the original film ID but has a different
        // directory inode. A rename on the same volume preserves both.
        let identity = "\(document.id)-\(volume ?? String(info.st_dev))-\(info.st_ino)"
        return support.appending(path: "com.rxlab.film-workflow/RecordingRecovery/\(identity)", directoryHint: .isDirectory)
    }

    private init(directory: URL, operationID: UUID) throws {
        // Locking the directory itself can block APFS clonefile operations
        // into that directory, including the recorder's own media copies.
        let folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        defer { Darwin.close(folder) }
        let fd = openat(folder, Self.leaseName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileLocking) }
        lease = handle
        self.operationID = operationID
        self.directory = directory
    }

    static func begin(_ document: ProjectDocument, operationID: UUID = UUID(), under base: URL? = nil) async throws -> RecordingCapture {
        // The owning project must be durable before the first samples arrive.
        try await document.session?.flush()
        let root = try root(document, under: base)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = root.appending(path: operationID.uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return try RecordingCapture(directory: folder, operationID: operationID)
    }

    static func interrupted(_ document: ProjectDocument, under base: URL? = nil) throws -> [RecordingCapture] {
        let root = try root(document, under: base)
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return [] }
        return try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            return try? RecordingCapture(directory: folder, operationID: id)
        }
    }

    func remove() throws {
        try FileManager.default.removeItem(at: directory)
        // Only succeeds when no other operation remains.
        _ = rmdir(directory.deletingLastPathComponent().path)
    }

    func screenPath(_ projectID: UUID) -> String {
        "Media/ScreenRecordings/\(projectID)/\(operationID)"
    }

    /// Copy the finished files into the projection in one move. The next
    /// document.applyChanges imports the files together with the SwiftData row.
    func stageScreen(_ projectID: UUID, in document: ProjectDocument) throws -> URL {
        let destination = document.storage.absoluteURL(for: screenPath(projectID))
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appending(path: ".import-\(UUID())")
        defer { try? manager.removeItem(at: temporary) }
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for item in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where item.lastPathComponent != Self.leaseName {
            try manager.copyItem(at: item, to: temporary.appending(path: item.lastPathComponent))
        }
        try manager.moveItem(at: temporary, to: destination)
        return destination
    }
}

nonisolated struct AudioRecordingCheckpoint: Codable {
    let projectID: UUID
    let settings: AudioRecordingSettings
    let inputSummary: String

    func streams(in directory: URL) throws -> [RecordedAudioStream] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return try urls.filter { $0.pathExtension == "caf" && $0.lastPathComponent != "mix.caf" }.compactMap { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            let metadata = url.appendingPathExtension("offset")
            let offset = (try? JSONDecoder().decode(Double.self, from: Data(contentsOf: metadata))) ?? 0
            guard (0...86400).contains(offset) else { throw CocoaError(.fileReadCorruptFile) }
            return RecordedAudioStream(url: url, startOffsetSeconds: offset)
        }
    }

    @MainActor
    func publish(_ streams: [RecordedAudioStream], from capture: RecordingCapture, to document: ProjectDocument,
                 project: AudioRecordingProject, recovered: Bool) async throws -> AudioRecordingTake {
        let takeID = capture.operationID
        let ext = settings.format.fileExtension
        let relativePath = "\(ProjectStorage.MediaKind.audioRecordings.rawValue)/\(projectID)/\(takeID).\(ext)"
        let destination = document.storage.absoluteURL(for: relativePath)
        let mix = capture.directory.appending(path: "mix.\(ext)")
        let duration = try await AudioRecordingExporter.mixAndExport(
            streams: streams, to: mix, format: settings.format, quality: settings.quality, channelMode: settings.channelMode
        )
        try Task.checkCancellation()
        guard project.modelContext != nil, !project.isDeleted else { throw CocoaError(.fileNoSuchFile) }
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: mix, to: destination)
        let take = AudioRecordingTake(
            name: recovered ? "\(project.name) · Recovered Take" : "\(project.name) \(project.takes.count + 1)",
            audioFilePath: relativePath, durationSeconds: max(0.01, duration), format: settings.format,
            quality: settings.quality, channelMode: settings.channelMode, inputSummary: inputSummary, project: project
        )
        take.id = takeID
        take.sampleRate = AudioRecordingExporter.effectiveSampleRate(for: settings.format, quality: settings.quality)
        take.denoiseStrength = settings.denoiseStrength
        document.container.mainContext.insert(take)
        project.updatedAt = Date()
        try document.container.mainContext.save()
        try await document.session?.flush()
        return take
    }
}
