import FilmCoreProtocol
import Foundation
import SwiftData
import UniformTypeIdentifiers
import VideoEditorCore

@MainActor
struct FilmLibraryService {
    let document: ProjectDocument
    let records: FilmRecords
    var context: ModelContext { document.container.mainContext }

    func call(_ method: String, _ params: FilmParams) async throws -> JSONValue {
        switch method {
        case "footage.list":
            let items = records.keys.sorted().compactMap { key -> JSONValue? in
                guard let row = records[key], row.parentID == nil, row.fields["name"] != nil else { return nil }
                let takes = records.filter { $0.value.parentID == key && $0.value.kind.hasSuffix("Take") }
                    .sorted { ($0.value.fields["createdAt"]?.double ?? 0) > ($1.value.fields["createdAt"]?.double ?? 0) }
                var item = summary(key, row.kind)
                item["name"] = row.fields["name"]
                item["groupID"] = row.fields["groupID"]
                item["takes"] = .array(takes.map { .object(summary($0.key, row.kind)) })
                if let last = takes.first {
                    item["activeTakeID"] = .string(last.key)
                    item["sourceID"] = .string("\(row.kind):\(last.key)")
                }
                return .object(item)
            }
            return .object(["items": .array(items)])
        case "recording.import", "footage.import":
            let url = URL(fileURLWithPath: try params.requiredString("path"))
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw RPCError.invalidParams("Expected a readable media file")
            }
            let type = UTType(filenameExtension: url.pathExtension)
            let kind: ImportedAssetKind
            if type?.conforms(to: .image) == true { kind = .image }
            else if type?.conforms(to: .audio) == true { kind = .audio }
            else if type?.conforms(to: .movie) == true || url.isBlenderProject { kind = .video }
            else { throw RPCError.invalidParams("Unsupported media format") }
            let asset = try await MediaImporter.importCopy(url: url, kind: kind,
                name: params["name"]?.string ?? url.deletingPathExtension().lastPathComponent,
                groupID: nil, storage: document.storage, context: context)
            return .object(summary(asset.id.uuidString, "imported"))
        case "footage.create":
            let kind = try params.requiredString("kind")
            let name = try params.requiredString("name")
            let prompt = params["prompt"]?.string ?? ""
            let id: UUID
            switch kind {
            case "remotion":
                let p = RemotionProject(name: name)
                p.createdViaMCP = true
                p.compositionSource = params["source"]?.string ?? RemotionCodeBuilder.defaultComposition(project: p)
                id = p.id
                context.insert(p)
            case "music":
                let p = MusicProject(name: name)
                p.promptText = prompt
                p.generalPrompt = prompt
                id = p.id
                context.insert(p)
            case "image":
                let p = ImageGenProject(name: name)
                p.prompt = prompt
                id = p.id
                context.insert(p)
            case "video":
                let p = VideoGenProject(name: name)
                p.prompt = prompt
                id = p.id
                context.insert(p)
            case "caption":
                let p = CaptionProject(name: name)
                id = p.projectUUID
                context.insert(p)
                if let path = params["path"]?.string {
                    p.audioFilePath = try document.storage.importAudio(from: URL(fileURLWithPath: path))
                }
                for (i, cue) in (params["segments"]?.array ?? []).enumerated() {
                    guard let start = cue["startMs"]?.int, let end = cue["endMs"]?.int, end > start, start >= 0,
                          let text = cue["text"]?.string else { throw RPCError.invalidParams("Invalid caption cue") }
                    let row = CaptionSegment(orderIndex: i, startMs: start, endMs: end, text: text)
                    row.project = p
                    context.insert(row)
                    p.audioDurationMs = max(end, p.audioDurationMs)
                }
            case "narration":
                let p = NarrativeProject(name: name)
                if let speaker = p.speakers.first, !prompt.isEmpty {
                    p.paragraphs = [.init(speakerId: speaker.id, emotion: "", content: prompt)]
                }
                id = p.id
                context.insert(p)
            case "group":
                let group = try ProjectGroupService.create(name: name, context: context)
                id = group.id
            case "sequence":
                let p = SequenceProject(name: name)
                id = p.id
                context.insert(p)
            default: throw RPCError.invalidParams("Unknown footage kind")
            }
            return .object(summary(id.uuidString, kind))
        case "footage.update", "footage.delete":
            let key = try params.identifier("id").uuidString
            guard var item = records[key], item.fields["name"] != nil else { throw RPCError.invalidParams("Unknown footage") }
            var next = records
            if method == "footage.delete" {
                if item.kind == "group" {
                    try ProjectGroupService.delete(ProjectGroupService.fetch(id: params.identifier("id"), context: context), context: context)
                    return .object(["deleted": .string(key)])
                }
                let ids = Set(records.filter { $0.value.parentID == key }.keys).union([key])
                for sequence in try context.fetch(FetchDescriptor<SequenceProject>()) where sequence.id.uuidString != key {
                    if sequence.timeline.allClips.contains(where: {
                        guard let id = DocumentMediaResolver.parse($0.source.id)?.1 else { return false }
                        return ids.contains(id.uuidString)
                    }) { throw RPCError.invalidParams("Remove timeline references first") }
                }
                next.removeValue(forKey: key)
            } else {
                if params["name"] != nil { item.fields["name"] = .string(try params.requiredString("name")) }
                if let prompt = params["prompt"], item.fields["prompt"] != nil { item.fields["prompt"] = prompt }
                if let take = params["activeTakeID"]?.string?.uppercased() {
                    guard var row = records[take], row.parentID == key, row.kind.hasSuffix("Take") else {
                        throw RPCError.invalidParams("Take does not belong to this footage")
                    }
                    // The v2 library represents the selected version by newest take.
                    row.fields["createdAt"] = try .encode(Date())
                    next[take] = row
                    for sequence in try context.fetch(FetchDescriptor<SequenceProject>()) {
                        var timeline = sequence.timeline
                        for t in timeline.tracks.indices {
                            for c in timeline.tracks[t].clips.indices {
                                let old = timeline.tracks[t].clips[c].source
                                guard let (_, id) = DocumentMediaResolver.parse(old.id),
                                      records[id.uuidString]?.parentID == key else { continue }
                                timeline.tracks[t].clips[c].source = ClipSource(id: "\(item.kind):\(take)",
                                    kind: old.kind, displayName: old.displayName)
                            }
                        }
                        if sequence.timeline != timeline { sequence.timeline = timeline }
                    }
                }
                item.fields["updatedAt"] = try .encode(Date())
                next[key] = item
            }
            try FilmTable.reconcile(.init(from: records, to: next), in: context)
            return .object(summary(key, item.kind))
        default: throw RPCError(-32601, "method.notFound")
        }
    }

    private func summary(_ id: String, _ kind: String) -> FilmParams {
        var result: FilmParams = ["id": .string(id), "kind": .string(kind)]
        if DocumentMediaResolver.SourceKindPrefix(rawValue: kind) != nil {
            result["sourceID"] = .string("\(kind):\(id)")
        }
        return result
    }

    func source(_ key: String) throws -> (ClipSource, Double) {
        guard let (type, id) = DocumentMediaResolver.parse(key), let row = records[id.uuidString],
              row.kind == type.rawValue + "Take" || ["imported", "caption", "remotion"].contains(row.kind) && row.kind == type.rawValue
        else { throw RPCError.invalidParams("Unknown sourceID") }
        let name = row.fields["name"] ?? row.parentID.flatMap { records[$0]?.fields["name"] }
        let duration = row.fields["durationSeconds"]?.double ?? (row.fields["audioDurationMs"]?.double ?? 0) / 1000
        let kind: SourceKind
        switch type {
        case .image: kind = .image
        case .music, .narration, .audioRecording: kind = .audio
        case .remotion: kind = .remotion
        case .caption: kind = .captions
        case .imported:
            switch row.fields["kind"]?.string {
            case "image": kind = .image
            case "audio": kind = .audio
            default: kind = .video
            }
        default: kind = .video
        }
        return (ClipSource(id: "\(type.rawValue):\(id)", kind: kind, displayName: name?.string ?? key), duration)
    }
}
