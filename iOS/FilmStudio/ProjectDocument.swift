import Foundation
import SwiftData
import VideoEditorCore

nonisolated enum FileStorage {
    static var tempDir: URL { .temporaryDirectory }
    static var appSupportURL: URL { .applicationSupportDirectory.appending(path: "com.rxlab.film-workflow") }
}

@MainActor
final class ProjectDocument: Identifiable {
    let mode: ProjectMode
    let storage: ProjectStorage
    let container: ModelContainer
    var context: ModelContext { container.mainContext }
    var name: String { storage.packageURL.deletingPathExtension().lastPathComponent }

    init(url: URL, mode: ProjectMode = .video) throws {
        self.mode = mode
        storage = ProjectStorage(packageURL: url)
        let config = ModelConfiguration(schema: Self.schema, url: storage.storeURL)
        container = try ModelContainer(for: Self.schema, configurations: [config])
        container.mainContext.autosaveEnabled = false
        ProjectStorage.register(storage, for: container)
    }

    deinit { ProjectStorage.unregister(container: container) }
}

nonisolated struct FilmError: LocalizedError, CustomStringConvertible {
    let errorDescription: String?
    // The agent SDK prints transport errors with String(describing:).
    var description: String { errorDescription ?? "" }
    init(_ message: String) { errorDescription = message }
}

enum CanvasFormat: String, CaseIterable {
    case landscape = "16:9", portrait = "9:16", square = "1:1"

    func sequence(name: String) -> SequenceProject {
        let sequence = SequenceProject(name: name)
        sequence.timeline = Timeline(id: sequence.id, width: self == .landscape ? 1920 : 1080,
                                     height: self == .portrait ? 1920 : 1080)
        return sequence
    }
}

extension ProjectDocument {
    static var library: URL { URL.applicationSupportDirectory.appending(path: "Films") }

    static func films() throws -> [URL] {
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        return try FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: [.contentModificationDateKey],
                                                          options: .skipsHiddenFiles)
            .filter(ProjectStorage.isPackage)
            .sorted { $0.modified > $1.modified }
    }

    private static func exists(_ name: String) -> Bool {
        [ProjectStorage.packageExtension, ProjectStorage.legacyExtension].contains { ext in
            FileManager.default.fileExists(atPath: library.appendingPathComponent(name).appendingPathExtension(ext).path)
        }
    }

    static func destination(_ name: String) throws -> URL {
        var name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if ProjectStorage.isPackageComponent(name) {
            name = (name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":") else {
            throw FilmError(String(localized: "Choose a film name without slashes, colons or a leading dot."))
        }
        let url = library.appendingPathComponent(name + "." + ProjectStorage.packageExtension, isDirectory: true)
        guard !exists(name) else { throw ProjectDocumentError.alreadyExists(url) }
        return url
    }

    static func create(_ name: String, format: CanvasFormat, mode: ProjectMode = .video) throws -> ProjectDocument {
        let url = try destination(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        do {
            let storage = ProjectStorage(packageURL: url)
            try storage.ensureDirectories()
            let metadata = DocumentMetadata(id: UUID(), formatVersion: DocumentMetadata.currentFormatVersion,
                                            createdAt: Date(), appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "iOS", mode: mode)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(metadata).write(to: storage.metadataURL, options: .atomic)
            let film = try ProjectDocument(url: url, mode: mode)
            if mode == .video {
                film.context.insert(format.sequence(name: String(localized: "Sequence 1")))
            } else {
                try BroadcastShow().save(to: url)
            }
            try film.context.save()
            return film
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    static func open(_ url: URL) throws -> ProjectDocument {
        let metadata = try readMetadata(at: url)
        guard metadata.formatVersion == DocumentMetadata.currentFormatVersion else {
            throw FilmError(String(localized: "Open this film in the latest Mac app to update its project format."))
        }
        let storage = ProjectStorage(packageURL: url)
        guard (try storage.storeURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
            throw ProjectDocumentError.missingStore(url)
        }
        let film = try ProjectDocument(url: url, mode: metadata.mode)
        for sequence in try film.context.fetch(FetchDescriptor<SequenceProject>()) {
            _ = try TimelineCodec.decode(sequence.timelineData)
        }
        try storage.ensureDirectories()
        return film
    }

    static func importCopy(_ source: URL) async throws -> ProjectDocument {
        let name = source.deletingPathExtension().lastPathComponent
        var candidate = name
        var number = 1
        while exists(candidate) {
            number += 1
            candidate = "\(name) \(number)"
        }
        let url = try destination(candidate)
        let root = library
        try await Task.detached {
            try stageCopy(source, root: root, destination: url)
        }.value
        do { return try open(url) }
        catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
    nonisolated private static func stageCopy(_ source: URL, root: URL, destination url: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let staged = root.appending(path: "." + UUID().uuidString)
        defer { try? fm.removeItem(at: staged) }
        try fm.copyItem(at: source, to: staged)
        guard try staged.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              let files = fm.enumerator(at: staged, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
            throw ProjectDocumentError.notAPackage(source)
        }
        for case let file as URL in files {
            if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                throw FilmError(String(localized: "Copy linked files into the film before importing it."))
            }
        }
        try fm.moveItem(at: staged, to: url)
    }

}

extension URL {
    var modified: Date { (try? resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
    var filmName: String { deletingPathExtension().lastPathComponent }
}
