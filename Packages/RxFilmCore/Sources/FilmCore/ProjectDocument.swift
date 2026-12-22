import Foundation
import SwiftData
import SQLite3
import FilmCoreProtocol

/// The daemon holds the package lease for this entire object's lifetime.
@MainActor
final class ProjectDocument {
    let id: UUID
    let packageURL: URL
    let container: ModelContainer
    let storage: ProjectStorage
    let metadata: DocumentMetadata

    private init(packageURL: URL, metadata: DocumentMetadata) throws {
        let storage = ProjectStorage(packageURL: packageURL)
        try storage.ensureDirectories()
        let configuration = ModelConfiguration(schema: Self.schema, url: storage.storeURL)
        let container = try ModelContainer(for: Self.schema, configurations: [configuration])
        ProjectStorage.register(storage, for: container)

        storage.recoverBlenderMedia(context: container.mainContext)
        self.id = metadata.id
        self.packageURL = storage.packageURL
        self.container = container
        self.storage = storage
        self.metadata = metadata
        container.mainContext.autosaveEnabled = false
    }

    static func create(at url: URL, mode: ProjectMode = .video, id: UUID = UUID()) throws -> ProjectDocument {
        let metadata = DocumentMetadata(id: id, formatVersion: DocumentMetadata.currentFormatVersion,
                                        createdAt: Date(), appVersion: FilmProtocol.coreVersion, mode: mode)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: url.appendingPathComponent(ProjectStorage.metadataFilename),
                                           options: .withoutOverwriting)
        return try ProjectDocument(packageURL: url, metadata: metadata)
    }

    /// Opens an existing film, validating its metadata and store.
    static func open(_ url: URL) throws -> ProjectDocument {
        let fm = FileManager.default
        let metadataURL = url.appendingPathComponent(ProjectStorage.metadataFilename)
        var metadata = try readMetadata(at: url)
        guard metadata.formatVersion <= DocumentMetadata.currentFormatVersion else {
            throw ProjectDocumentError.unsupportedFormat(metadata.formatVersion)
        }
        // Never let SwiftData recreate an empty library and make recovery
        // mistake the film's committed Blender movies for abandoned renders.
        let storage = ProjectStorage(packageURL: url)
        if fm.fileExists(atPath: storage.blenderRoot.path),
           (try? storage.storeURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 == 0 {
            throw ProjectDocumentError.missingStore(url)
        }
        let needsMigration = metadata.formatVersion < DocumentMetadata.currentFormatVersion
        if needsMigration {
            let backup = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".before-recording-migration-" + UUID().uuidString)
            try fm.copyItem(at: url, to: backup)
            metadata.formatVersion = DocumentMetadata.currentFormatVersion
        }
        let document = try ProjectDocument(packageURL: url, metadata: metadata)
        if needsMigration {
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(metadata).write(to: metadataURL, options: .atomic)
        }
        return document
    }

    func save() throws {
        if container.mainContext.hasChanges { try container.mainContext.save() }
    }

    func close() throws {
        defer { ProjectStorage.unregister(container: container) }
        try save()
        var db: OpaquePointer?
        let status = sqlite3_open_v2(storage.storeURL.path, &db, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK else { throw ProjectDocumentError.missingStore(packageURL) }
        sqlite3_busy_timeout(db, 2500)
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        guard sqlite3_prepare_v2(db, "PRAGMA wal_checkpoint(TRUNCATE)", -1, &query, nil) == SQLITE_OK,
              sqlite3_step(query) == SQLITE_ROW, sqlite3_column_int(query, 0) == 0 else {
            throw RPCError(-32004, "film.checkpointFailed")
        }
    }
}
