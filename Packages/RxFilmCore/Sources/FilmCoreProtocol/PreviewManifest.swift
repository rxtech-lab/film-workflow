import Foundation

/// One immutable snapshot of all media the player needs. No playback-time RPCs.
public struct SequencePreviewSnapshot: Codable, Sendable, Equatable {
    public let sequenceID: UUID
    public let sequenceRevision: Int
    public let previewRevision: Int
    public let language: String
    public let timeline: JSONValue
    /// Every current source ID is listed, even when its data was withheld
    /// because the client already has that version. Nil on older daemons.
    public let sourceVersions: [String: String]?
    public let sources: [String: PreviewSource]

    public init(sequenceID: UUID, sequenceRevision: Int, previewRevision: Int, language: String,
                timeline: JSONValue, sources: [String: PreviewSource], sourceVersions: [String: String]? = nil) {
        self.sequenceID = sequenceID
        self.sequenceRevision = sequenceRevision
        self.previewRevision = previewRevision
        self.language = language
        self.timeline = timeline
        self.sources = sources
        self.sourceVersions = sourceVersions
    }

    /// Rebuild the current manifest from a negotiated delta. Never fill a
    /// missing entry with bytes from a different source version.
    public func resolvingSources(from cached: Self?) throws -> Self {
        guard let sourceVersions else { return self }
        var complete = sources
        for (id, version) in sourceVersions where complete[id] == nil {
            guard let cached, cached.sequenceID == sequenceID,
                  cached.sourceVersions?[id] == version, let source = cached.sources[id] else {
                throw RPCError.incompatible
            }
            complete[id] = source
        }
        return Self(sequenceID: sequenceID, sequenceRevision: sequenceRevision, previewRevision: previewRevision,
                    language: language, timeline: timeline, sources: complete, sourceVersions: sourceVersions)
    }
}

public struct PreviewSource: Codable, Sendable, Equatable {
    public enum Failure: String, Codable, Sendable {
        case missing, unrendered
    }
    public struct Cue: Codable, Sendable, Equatable {
        public let start: Double
        public let end: Double
        public let text: String
        public let translations: [String: String]

        public init(start: Double, end: Double, text: String, translations: [String: String]) {
            self.start = start
            self.end = end
            self.text = text
            self.translations = translations
        }
    }

    public let kind: String
    public var path: String?
    public var width: Double?
    public var height: Double?
    public var duration: Double?
    public var frameDuration: Double?
    public var reversedAudioPath: String?
    public var cues: [Cue]?
    public var files: [String: String]?
    public var publicDirectory: String?
    public var failure: Failure?

    public init(kind: String) { self.kind = kind }
}
