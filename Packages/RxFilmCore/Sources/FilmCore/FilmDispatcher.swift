import Foundation
import SwiftData
import FilmCoreProtocol
import VideoEditorCore

typealias FilmParams = [String: JSONValue]
typealias FilmNotify = @MainActor (String, JSONValue) -> Void

extension Dictionary where Key == String, Value == JSONValue {
    func requiredString(_ key: String) throws -> String {
        guard let value = self[key]?.string, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw RPCError.invalidParams("Missing \(key)") }
        return value
    }

    func identifier(_ key: String) throws -> UUID {
        guard let id = UUID(uuidString: try requiredString(key)) else {
            throw RPCError.invalidParams("Invalid \(key)")
        }
        return id
    }
}

@MainActor
final class FilmDispatcher {
    private let sessionID = UUID()
    private var document: ProjectDocument?
    private var motion: MotionService?
    private let generation = GenerationService()
    private var revision = 0
    private var sequenceRevisions = [String: Int]()
    private var previewRevisions = [String: Int]()
    private var records = FilmRecords()
    private var accepted = [String: (String, FilmParams, JSONValue)]()
    private var order = [String]()

    func open(at url: URL, create: Bool, filmID: UUID? = nil, mode: String? = nil) throws {
        guard document == nil else { throw RPCError.invalidParams("A film is already open") }
        let film = try create
            ? ProjectDocument.create(at: url, mode: mode.flatMap(ProjectMode.init) ?? .video, id: filmID ?? UUID())
            : ProjectDocument.open(url)
        records = try FilmTable.records(film.container.mainContext)
        document = film
        motion = MotionService(document: film)
    }

    func close() throws {
        defer { document = nil; motion = nil }
        try document?.close()
    }

    func disconnect(clientID: String) { generation.disconnect(clientID) }

    func call(_ method: String, params: FilmParams, clientID: String,
              notify: @escaping FilmNotify) async throws -> JSONValue {
        let context = document?.container.mainContext
        func provider() async throws -> JSONValue {
            try await generation.handle(method, params: params, context: context, clientID: clientID, notify: notify)
        }
        if method == "initialize" {
            _ = try await provider()
            return .object(["sessionID": .string(sessionID.uuidString), "clientID": .string(clientID)])
        }
        if method.hasPrefix("auth.") || method == "models.list" { return try await provider() }
        guard let film = document, let context, let motion else { throw RPCError.invalidParams("Open a film first") }
        let workspace = film.packageURL.appendingPathComponent("Workspace.json")
        switch method {
        case "film.info", "film.open", "film.create":
            return .object(["filmID": .string(film.id.uuidString), "sessionID": .string(sessionID.uuidString),
                            "path": .string(film.packageURL.path), "mode": .string(film.metadata.mode.rawValue),
                            "formatVersion": .int(film.metadata.formatVersion), "revision": .int(revision)])
        case "workspace.load":
            guard FileManager.default.fileExists(atPath: workspace.path) else { return .object([:]) }
            return (try? JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: workspace))) ?? .object([:])
        case "workspace.save":
            guard let layout = params["layout"]?.object else { throw RPCError.invalidParams("Expected layout") }
            try JSONEncoder().encode(layout).write(to: workspace, options: .atomic)
            return .object(["saved": .bool(true)])
        case "document.snapshot":
            let subset = params["entityIDs"]?.array.map { Set($0.compactMap(\.string)) }
            let rows = subset.map { keys in records.filter { keys.contains($0.key) } } ?? records
            return try .encode(DocumentSnapshot(filmID: film.id, sessionID: sessionID, revision: revision,
                records: rows, sequenceRevisions: sequenceRevisions, previewRevisions: previewRevisions))
        default: break
        }
        let mutation = params["mutationID"]?.string
        if let mutation, let previous = accepted[mutation] {
            guard previous.0 == method, previous.1 == params else { throw RPCError.invalidParams("mutationID reused") }
            return previous.2
        }
        let sequenceID = params["sequenceID"]?.string?.uppercased() ?? ""
        let version = sequenceRevisions[sequenceID, default: 0]
        let library = FilmLibraryService(document: film, records: records)
        let result: JSONValue
        var mediaPaths = Set<String>()
        do {
            try Task.checkCancellation()
            switch method {
            case "document.applyChanges":
                guard params["expectedRevision"]?.int == revision else {
                    throw RPCError(-32020, "document.conflict", data: .object(["revision": .int(revision)]))
                }
                guard let changes = try params["changes"]?.decode(RecordChanges.self), mutation != nil else {
                    throw RPCError.invalidParams("Expected changes and mutationID")
                }
                var targets = Set(changes.updated.keys).union(changes.deleted)
                for key in Array(targets) {
                    if let owner = (changes.updated[key] ?? records[key])?.parentID { targets.insert(owner) }
                }
                try generation.requireIdle(targets)
                for (id, item) in changes.updated {
                    if let old = records[id], old.kind != item.kind || old.parentID != item.parentID {
                        throw RPCError.invalidParams("Cannot change an entity's type or parent")
                    }
                    if item.kind == "sequence" {
                        guard let data = try item.fields["timelineData"]?.decode(Data.self) else {
                            throw RPCError.invalidParams("Missing timeline")
                        }
                        // Preserve installed effects from other machines when the
                        // editor saves an existing film with missing plug-ins.
                        try SequenceEditingService.validate(TimelineCodec.decode(data), requireDefinitions: false)
                    }
                }
                try FilmTable.reconcile(changes, in: context)
                if let files = try params["files"]?.decode([FilmMediaStaging.File].self) {
                    try FilmMediaStaging.promote(files, into: film.packageURL) { try film.save() }
                    mediaPaths = Set(files.map(\.path))
                }
                result = .object([:])
            case "sequence.previewSnapshot", "sequence.render", "remotion.edit", "remotion.screenshot", "remotion.render",
                 "remotion.readFiles", "remotion.writeFiles", "remotion.editFiles":
                var arguments = params
                arguments["sequenceRevision"] = .int(version)
                arguments["previewRevision"] = .int(previewRevisions[sequenceID, default: 0])
                result = try await motion.call(method, params: arguments, notify: notify)
            case _ where method == "caption.transcribe" || method == "caption.translate" || method.hasPrefix("generate."):
                result = try await provider()
            case _ where method.hasPrefix("caption."):
                if method == "caption.updateSegment" { try generation.requireIdle([try params.identifier("captionID").uuidString]) }
                result = try await CaptionService(context: context).call(method, params)
            case _ where method.hasPrefix("sequence."):
                result = try SequenceEditingService(context: context, library: library)
                    .call(method, params, revision: version)
            case _ where method == "recording.import" || method.hasPrefix("footage."):
                if method == "footage.delete" || method == "footage.update" {
                    try generation.requireIdle([try params.identifier("id").uuidString])
                }
                result = try await library.call(method, params)
            default: throw RPCError(-32601, "method.notFound")
            }
            try film.save()
        } catch {
            context.rollback()
            // A job may have durably saved its submission before polling failed.
            try? publish(context, clientID: clientID, mutation: mutation, notify: notify)
            throw error
        }
        if FilmMethod.all.first(where: { $0.name == method })?.mutating == true {
            try publish(context, clientID: clientID, mutation: mutation, mediaPaths: mediaPaths, notify: notify)
        }
        var answer = result
        if method == "document.applyChanges" || method.hasPrefix("sequence.") && result["timeline"] != nil {
            var object = result.object ?? [:]
            object["revision"] = .int(revision)
            if method != "sequence.previewSnapshot", let key = object["sequenceID"]?.string {
                object["sequenceRevision"] = .int(sequenceRevisions[key, default: 0])
                object["previewRevision"] = .int(previewRevisions[key, default: 0])
                object["updatedAt"] = records[key]?.fields["updatedAt"]
            }
            answer = .object(object)
        }
        if let mutation, ["sequence.applyEdit", "document.applyChanges"].contains(method) {
            accepted[mutation] = (method, params, answer)
            order.append(mutation)
            if order.count > 512 { accepted.removeValue(forKey: order.removeFirst()) }
        }
        return answer
    }

    private func publish(_ context: ModelContext, clientID: String, mutation: String?,
                         mediaPaths: Set<String> = [], notify: FilmNotify) throws {
        let current = try FilmTable.records(context)
        let delta = RecordChanges(from: records, to: current)
        guard !delta.isEmpty || !mediaPaths.isEmpty else { return }
        let ids = Set(delta.updated.keys).union(delta.deleted)
        var changed = ids
        if !mediaPaths.isEmpty {
            for path in mediaPaths {
                let parts = path.split(separator: "/")
                let index = parts.first == "Remotion" ? 1 : 2
                guard parts.count > index,
                      let owner = UUID(uuidString: String(parts[index]))?.uuidString, current[owner] != nil else { continue }
                changed.insert(owner)
            }
            for (id, row) in current {
                for (name, value) in row.fields where name.hasSuffix("Path") || name.hasSuffix("Paths") {
                    if let path = value.string, mediaPaths.contains(path) { changed.insert(id) }
                    if let paths = value.array, paths.contains(where: { $0.string.map(mediaPaths.contains) == true }) {
                        changed.insert(id)
                    }
                }
            }
        }
        for id in ids {
            guard let row = current[id] ?? records[id] else { continue }
            if let parent = row.parentID { changed.insert(parent) }
            if let project = row.fields["projectID"]?.string { changed.insert(project) }
        }
        if changed.contains(where: { current[$0]?.kind == "screenRecordingTake" || current[$0]?.kind == "screenRecording" }) {
            for take in try context.fetch(FetchDescriptor<RecordingTake>())
            where changed.contains(take.id.uuidString) || take.project.map({ changed.contains($0.id.uuidString) }) == true {
                changed.formUnion(take.components.map { $0.id.uuidString })
            }
        }
        var affected = Set<String>()
        var sources = Set<String>()
        for sequence in try context.fetch(FetchDescriptor<SequenceProject>()) {
            let key = sequence.id.uuidString
            let row = current[key]
            if row?.fields["timelineData"] != records[key]?.fields["timelineData"] {
                sequenceRevisions[key, default: 0] += 1
                affected.insert(key)
            }
            if row?.fields["activeLanguage"] != records[key]?.fields["activeLanguage"] { affected.insert(key) }
            for clip in sequence.timeline.allClips {
                let source = clip.source.id
                guard let (_, uuid) = DocumentMediaResolver.parse(source) else { continue }
                let id = uuid.uuidString
                if changed.contains(id) || current[id]?.parentID.map(changed.contains) == true {
                    affected.insert(key)
                    sources.insert(source)
                }
            }
        }
        for id in affected { previewRevisions[id, default: 0] += 1 }
        records = current
        revision += 1
        notify("document.changed", try .encode(DocumentChange(sessionID: sessionID, originClientID: clientID,
            mutationID: mutation, previousRevision: revision - 1, revision: revision,
            changedEntityIDs: delta.updated.keys.sorted(), deletedEntityIDs: delta.deleted,
            affectedSequenceIDs: affected.sorted(), affectedSourceIDs: sources.sorted())))
    }
}
