import Foundation

/// Stable document identities are independent of a particular SwiftData store.
public struct FilmRecord: Codable, Equatable, Sendable {
    public let kind: String
    public var fields: [String: JSONValue]
    public var parentID: String?
    public init(kind: String, fields: [String: JSONValue], parentID: String? = nil) {
        self.kind = kind
        self.fields = fields
        self.parentID = parentID
    }
}

public typealias FilmRecords = [String: FilmRecord]

public struct DocumentSnapshot: Codable, Sendable {
    public let filmID: UUID
    public let sessionID: UUID
    public let revision: Int
    public let records: FilmRecords
    public let sequenceRevisions: [String: Int]
    public let previewRevisions: [String: Int]

    public init(filmID: UUID, sessionID: UUID, revision: Int, records: FilmRecords,
                sequenceRevisions: [String: Int], previewRevisions: [String: Int]) {
        self.filmID = filmID
        self.sessionID = sessionID
        self.revision = revision
        self.records = records
        self.sequenceRevisions = sequenceRevisions
        self.previewRevisions = previewRevisions
    }
}

public struct RecordChanges: Codable, Sendable {
    public var updated: FilmRecords
    public var deleted: [String]
    public var isEmpty: Bool { updated.isEmpty && deleted.isEmpty }

    public init(from previous: FilmRecords, to current: FilmRecords) {
        updated = current.filter { previous[$0.key] != $0.value }
        deleted = previous.keys.filter { current[$0] == nil }
    }

    public func applying(to records: FilmRecords) -> FilmRecords {
        var result = records
        for key in deleted { result.removeValue(forKey: key) }
        result.merge(updated) { _, new in new }
        return result
    }
}

public struct DocumentChange: Codable, Sendable {
    public let sessionID: UUID
    public let originClientID: String
    public let mutationID: String?
    public let previousRevision: Int
    public let revision: Int
    public let changedEntityIDs: [String]
    public let deletedEntityIDs: [String]
    public let affectedSequenceIDs: [String]
    public let affectedSourceIDs: [String]

    public init(sessionID: UUID, originClientID: String, mutationID: String?, previousRevision: Int,
                revision: Int, changedEntityIDs: [String], deletedEntityIDs: [String],
                affectedSequenceIDs: [String], affectedSourceIDs: [String]) {
        self.sessionID = sessionID
        self.originClientID = originClientID
        self.mutationID = mutationID
        self.previousRevision = previousRevision
        self.revision = revision
        self.changedEntityIDs = changedEntityIDs
        self.deletedEntityIDs = deletedEntityIDs
        self.affectedSequenceIDs = affectedSequenceIDs
        self.affectedSourceIDs = affectedSourceIDs
    }
}
