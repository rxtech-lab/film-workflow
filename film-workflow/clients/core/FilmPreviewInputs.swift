import CoreGraphics
import FilmCoreProtocol
import FilmMotionRuntime
import Foundation
import VideoEditorCore

/// The two local players (MotionSwift picture and AVFoundation transport)
/// share one preparation request per sequence, language and source revision.
/// Local trimming and skimming reuse that snapshot without sending edits.
@MainActor
final class FilmPreviewInputs {
    private struct Key: Equatable {
        let language: String
        let revision: Int
    }

    private struct Entry {
        let key: Key
        let token: UUID
        let request: Task<SequencePreviewSnapshot, Error>
    }

    private var entries: [UUID: Entry] = [:]
    private var prepared: [UUID: SequencePreviewSnapshot] = [:]

    func invalidate(_ id: UUID) {
        entries.removeValue(forKey: id)?.request.cancel()
        prepared[id] = nil
    }

    func snapshot(for id: UUID, language: String, document: ProjectDocument) async throws -> SequencePreviewSnapshot {
        guard let session = document.session else { throw RPCError.disconnected }
        let key = Key(language: language, revision: session.previewRevision(for: id))
        let entry: Entry
        if let cached = entries[id], cached.key == key {
            entry = cached
        } else {
            entries[id]?.request.cancel()
            let cached = prepared[id]
            entry = Entry(key: key, token: UUID(), request: Task {
                var params: [String: JSONValue] = [
                    "sequenceID": .string(id.uuidString), "language": .string(language)
                ]
                if let versions = cached?.sourceVersions {
                    params["knownSourceVersions"] = .object(versions.mapValues(JSONValue.string))
                }
                let value = try await session.call("sequence.previewSnapshot", params: params)
                try Task.checkCancellation()
                let snapshot = try value.decode(SequencePreviewSnapshot.self)
                guard snapshot.sequenceID == id, snapshot.language == language else { throw RPCError.incompatible }
                return try snapshot.resolvingSources(from: cached)
            })
            entries[id] = entry
        }
        let result: SequencePreviewSnapshot
        do {
            result = try await entry.request.value
        } catch {
            if entries[id]?.token == entry.token { entries[id] = nil }
            throw error
        }
        try Task.checkCancellation()
        guard entries[id]?.token == entry.token, key.revision == session.previewRevision(for: id) else {
            throw CancellationError()
        }
        prepared[id] = result
        return result
    }
}

/// The AVFoundation composition builder can ask for each clip independently.
/// The result is already mapped by source ID, so these are local lookups.
struct FilmPreviewAudioResolver: MediaResolver {
    private let prepared: Task<MotionSequenceSources, Error>

    @MainActor
    init(sequenceID: UUID, timeline: Timeline, language: String, document: ProjectDocument) {
        prepared = Task {
            let snapshot = try await document.previewInputs.snapshot(for: sequenceID, language: language, document: document)
            return MotionSequenceSources(manifest: snapshot.sources, timeline: timeline)
        }
    }

    func resolve(_ source: ClipSource) async throws -> ResolvedMedia {
        let sources = try await prepared.value
        if let media = sources.media[source.id] { return media }
        if let error = sources.failures[source.id] { throw error }
        throw MediaResolverError.missing(source)
    }

    func reversedAudio(for url: URL) async throws -> URL {
        let sources = try await prepared.value
        guard let reversed = sources.reversedAudio[url] else {
            throw RPCError(-32021, "Reversed audio was unavailable for \(url.lastPathComponent).")
        }
        return reversed
    }

    func thumbnail(for source: ClipSource, at time: TimeInterval) async -> CGImage? { nil }
}
