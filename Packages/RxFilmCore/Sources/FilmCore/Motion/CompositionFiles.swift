import FilmCoreProtocol
import Foundation

/// The source files of one composition, or of one of its translations.
///
/// A batch is applied completely or not at all. The code itself isn't compiled here, so an
/// agent can write a film file by file and repair a file that doesn't compile yet.
struct CompositionFiles {
    struct Edit {
        let path, oldString, newString: String
    }

    static let entry = "src/Composition.tsx"
    /// Rendering needs these files. They can be edited but not deleted.
    private static let required: Set<String> = [entry.lowercased(), "src/index.ts", "src/root.tsx"]
    private static let extensions: Set<String> = ["ts", "tsx", "js", "jsx", "json"]
    /// The compiler skips larger files.
    private static let maximumBytes = 4 << 20

    /// The folder that contains `src/`.
    let root: URL

    /// Resolves a path such as `src/scenes/City.tsx`. Never leaves `src/`, also not through a link.
    func url(_ path: String) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 1, parts[0] == "src", parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
              !path.contains("\0") else {
            throw RPCError.invalidParams("Expected a path inside src, such as src/scenes/City.tsx: \(path)")
        }
        guard Self.extensions.contains((path as NSString).pathExtension) else {
            throw RPCError.invalidParams("Expected a ts, tsx, js, jsx or json file: \(path)")
        }
        let url = root.appendingPathComponent(path)
        // Links can only be resolved in the part of the path that exists.
        var existing = url
        for _ in parts where !FileManager.default.fileExists(atPath: existing.path) { existing.deleteLastPathComponent() }
        let folder = root.resolvingSymlinksInPath().path + "/"
        guard (existing.resolvingSymlinksInPath().path + "/").hasPrefix(folder) else {
            throw RPCError.invalidParams("The path leaves the composition: \(path)")
        }
        return url
    }

    func read(_ path: String) throws -> String {
        let url = try url(path)
        guard FileManager.default.fileExists(atPath: url.path) else { throw RPCError.invalidParams("File not found: \(path)") }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Replace or create `files` and remove `deleted`. If `commit` fails, the previous files are put back.
    func write(_ files: [(path: String, source: String)], deleting deleted: [String] = [], commit: () throws -> Void) throws {
        guard !files.isEmpty || !deleted.isEmpty else { throw RPCError.invalidParams("Expected at least one file.") }
        // A Mac volume usually ignores case, so two spellings can be one file.
        let paths = files.map(\.path) + deleted
        guard Set(paths.map { $0.lowercased() }).count == paths.count else {
            throw RPCError.invalidParams("Name each file once.")
        }
        for file in files {
            guard !file.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RPCError.invalidParams("A nonempty source is required: \(file.path)")
            }
            guard file.source.utf8.count < Self.maximumBytes else { throw RPCError.invalidParams("The file is too large: \(file.path)") }
        }
        let fm = FileManager.default
        var changes: [(url: URL, source: String?, previous: Data?)] = []
        for file in files {
            let url = try url(file.path)
            changes.append((url, file.source, fm.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil))
        }
        for path in deleted {
            guard !Self.required.contains(path.lowercased()) else { throw RPCError.invalidParams("This file can’t be deleted: \(path)") }
            let url = try url(path)
            guard fm.fileExists(atPath: url.path) else { throw RPCError.invalidParams("File not found: \(path)") }
            changes.append((url, nil, try Data(contentsOf: url)))
        }
        do {
            for change in changes {
                guard let source = change.source else { try fm.removeItem(at: change.url); continue }
                // An unchanged file keeps its date, so previews don't rebuild.
                let data = Data(source.utf8)
                if data == change.previous { continue }
                try fm.createDirectory(at: change.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: change.url, options: .atomic)
            }
            try commit()
        } catch {
            for change in changes {
                if let previous = change.previous { try? previous.write(to: change.url, options: .atomic) }
                else { try? fm.removeItem(at: change.url) }
            }
            throw error
        }
    }

    /// Apply edits in order. Each old string must match exactly one place in its file.
    func edited(_ edits: [Edit]) throws -> [(path: String, source: String)] {
        guard !edits.isEmpty else { throw RPCError.invalidParams("Expected at least one edit.") }
        var files: [(path: String, source: String)] = []
        for (number, edit) in edits.enumerated() {
            let index = files.firstIndex { $0.path == edit.path }
            let source = try index.map { files[$0].source } ?? read(edit.path)
            let matches = edit.oldString.isEmpty ? 0 : source.components(separatedBy: edit.oldString).count - 1
            guard matches == 1 else {
                throw RPCError.invalidParams("Edit \(number + 1): oldString matches \(matches) places in \(edit.path). "
                    + "It must match exactly one. No edits were applied.")
            }
            let result = source.replacingOccurrences(of: edit.oldString, with: edit.newString)
            if let index { files[index].source = result } else { files.append((edit.path, result)) }
        }
        return files
    }
}
