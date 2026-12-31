import Darwin
import FilmCoreProtocol
import Foundation

/// Convert one portable cut through the same writer as a new editor project.
/// No raw SwiftData rows, credentials or cached renders cross the boundary.
@MainActor
struct PortableSequenceImport {
    private typealias Fields = [String: JSONValue]
    private let root: URL
    private let sourceID: UUID
    private let sequence: JSONValue
    private let items: [String: JSONValue]
    private let writer = FilmRPCClient()

    init(source: URL, sequence id: UUID) throws {
        let root = source.standardizedFileURL.resolvingSymlinksInPath()
        let metadata = try Self.read("Document.json", at: root)
        guard metadata["storage"]?.string == "filmstudio-portable-v1", metadata["formatVersion"]?.int == 3,
              metadata["mode"]?.string == "video", let sourceID = metadata["id"]?.string.flatMap(UUID.init(uuidString:)) else {
            throw RPCError.invalidParams("Expected a portable Linux video project")
        }
        let library = try Self.read("Portable.json", at: root)
        guard let sequence = library["sequences"]?[id.uuidString], sequence["id"]?.string == id.uuidString,
              let assets = library["footage"]?.object else {
            throw RPCError.invalidParams("Missing portable sequence or footage")
        }
        var items = [String: JSONValue]()
        for (key, asset) in assets {
            guard asset["id"]?.string == key else { throw RPCError.invalidParams("Invalid portable footage ID") }
            for item in [asset] + (asset["takes"]?.array ?? []) {
                guard let uuid = item["id"]?.string, UUID(uuidString: uuid)?.uuidString == uuid,
                      let kind = item["kind"]?.string, kind == asset["kind"]?.string,
                      items.updateValue(item, forKey: "\(kind):\(uuid)") == nil else {
                    throw RPCError.invalidParams("Invalid or duplicate portable media identity")
                }
            }
        }
        self.root = root
        self.sourceID = sourceID
        self.sequence = sequence
        self.items = items
    }

    private static func read(_ name: String, at root: URL) throws -> JSONValue {
        let file = root.appendingPathComponent(name)
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, size <= 64 * 1024 * 1024 else {
            throw RPCError.invalidParams("Invalid portable file \(name)")
        }
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    }

    func write(to destination: URL, executable: URL, resources: String?) async throws -> JSONValue {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let target = parent.appendingPathComponent(destination.lastPathComponent)
        guard target.pathExtension.lowercased() == ProjectStorage.packageExtension, !fm.fileExists(atPath: target.path),
              !target.path.hasPrefix(root.path + "/") else {
            throw RPCError.invalidParams("Choose a new .flowcycut destination outside the portable film")
        }
        let stage = parent.appendingPathComponent(".film-import-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let package = stage.appendingPathComponent("Import.flowcycut", isDirectory: true)
        do {
            _ = try await writer.connect(film: package, executable: executable, create: true,
                initialize: ["auth": .object(["mode": .string("host")])], noAttach: true, resources: resources)
            let info = try await writer.call("film.info")
            let result = try await copyTimeline()
            try await writer.disconnect()
            try Task.checkCancellation()
            // A competing import might have claimed the output name while the writer ran.
            guard renamex_np(package.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return .object(["filmID": info["filmID"] ?? .null, "formatVersion": info["formatVersion"] ?? .null,
                            "path": .string(target.path), "sourceFilmID": .string(sourceID.uuidString),
                            "sequenceID": result.id, "sourceIDs": .object(result.sources)])
        } catch {
            await writer.close()
            throw error
        }
    }

    private func copyTimeline() async throws -> (id: JSONValue, sources: Fields) {
        guard var cut = sequence["timeline"]?.object, let tracks = cut["tracks"]?.array,
              let name = sequence["name"], let width = cut["width"], let height = cut["height"], let fps = cut["fps"]
        else { throw RPCError.invalidParams("Missing portable timeline") }
        var sources = Fields()
        var imported = [JSONValue]()
        for track in tracks {
            guard var lane = track.object, let clips = lane["clips"]?.array else {
                throw RPCError.invalidParams("Invalid portable track")
            }
            var updated = [JSONValue]()
            for value in clips {
                guard var clip = value.object, var source = clip["source"]?.object,
                      let key = source["id"]?.string, let item = items[key] else {
                    throw RPCError.invalidParams("Unresolved portable clip source")
                }
                if sources[key] == nil { sources[key] = try await copySource(item) }
                source["id"] = sources[key]
                source["kind"] = item["kind"]?.string == "remotion" ? .string("remotion") : item["mediaKind"]
                clip["source"] = .object(source)
                if var transform = clip["transform"]?.object, transform["scale"] == nil {
                    transform["scale"] = .int(1)
                    clip["transform"] = .object(transform)
                }
                updated.append(.object(clip))
            }
            lane["clips"] = .array(updated)
            imported.append(.object(lane))
        }
        let created = try await writer.call("sequence.create", params: [
            "name": name, "width": width, "height": height, "fps": fps
        ])
        guard let id = created["sequenceID"], let timelineID = created["timeline"]?["id"],
              let revision = created["sequenceRevision"] else { throw RPCError.incompatible }
        cut["id"] = timelineID
        cut["tracks"] = .array(imported)
        _ = try await writer.call("sequence.applyEdit", params: [
            "sequenceID": id, "expectedSequenceRevision": revision,
            "timeline": .object(cut), "mutationID": .string(UUID().uuidString)
        ])
        return (id, sources)
    }

    private func mediaPath(_ item: JSONValue) throws -> JSONValue {
        guard let id = item["id"]?.string, let ext = item["extension"]?.string,
              ext.range(of: #"^\.[a-z0-9]{1,12}$"#, options: .regularExpression) != nil else {
            throw RPCError.invalidParams("Invalid portable media filename")
        }
        var url = root
        for component in ["Media", "Imported", id + ext] {
            url.appendPathComponent(component)
            let attributes = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard attributes.isSymbolicLink == false else { throw RPCError.invalidParams("Linked portable media") }
        }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw RPCError.invalidParams("Missing portable media")
        }
        return .string(url.path)
    }

    private func copySource(_ item: JSONValue) async throws -> JSONValue {
        guard let name = item["name"], let kind = item["kind"]?.string else {
            throw RPCError.invalidParams("Missing portable source metadata")
        }
        var fields: Fields = ["name": name, "kind": .string(kind)]
        let created: JSONValue
        switch kind {
        case "caption":
            let cues = item["segments"]?.array ?? []
            fields["segments"] = .array(cues)
            if item["extension"] != nil { fields["path"] = try mediaPath(item) }
            created = try await writer.call("footage.create", params: fields)
            guard let id = created["id"] else { throw RPCError.incompatible }
            let response = try await writer.call("caption.listSegments", params: ["captionID": id])
            guard let segments = response["segments"]?.array, segments.count == cues.count else {
                throw RPCError.invalidParams("Caption import changed the segment count")
            }
            for (cue, segment) in zip(cues, segments) {
                guard let segmentID = segment["segmentID"], segment["startMs"] == cue["startMs"],
                      segment["endMs"] == cue["endMs"], segment["text"] == cue["text"] else {
                    throw RPCError.invalidParams("Caption import changed the segment order")
                }
                for (language, text) in cue["translations"]?.object ?? [:] {
                    guard !language.isEmpty else { throw RPCError.invalidParams("Empty caption translation language") }
                    _ = try await writer.call("caption.updateSegment", params: [
                        "captionID": id, "segmentID": segmentID, "language": .string(language), "text": text
                    ])
                }
            }
        case "remotion":
            guard let projects = item["projects"]?.object, let entry = projects[""]?["src/Composition.tsx"] else {
                throw RPCError.invalidParams("Missing original composition")
            }
            fields["source"] = entry
            created = try await writer.call("footage.create", params: fields)
            guard let id = created["id"] else { throw RPCError.incompatible }
            for language in projects.keys.sorted() {
                guard let files = projects[language]?.object, files["src/Composition.tsx"] != nil,
                      files["src/index.ts"] != nil else { throw RPCError.invalidParams("Missing composition entry points") }
                let writes = files.map { JSONValue.object(["path": .string($0.key), "source": $0.value]) }
                _ = try await writer.call("remotion.writeFiles", params: [
                    "footageID": id, "language": .string(language), "files": .array(writes)
                ])
            }
        case "imported", "image", "music", "video", "narration":
            created = try await writer.call("footage.import", params: ["name": name, "path": try mediaPath(item)])
        default:
            throw RPCError.invalidParams("Unsupported portable source \(kind)")
        }
        guard let key = created["sourceID"] else { throw RPCError.incompatible }
        return key
    }
}
