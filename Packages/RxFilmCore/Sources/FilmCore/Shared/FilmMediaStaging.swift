import Foundation
import FilmCoreProtocol

/// Legacy importers, capture sessions and native source editors require writable
/// URLs. Give them private copies outside the package. Only the daemon promotes
/// changed files, and only below the film's media roots.
nonisolated struct FilmMediaStaging {
    static let roots = ["Media", "Remotion", "Renders", "Cache/Thumbnails", "TemplateApplications", "Broadcast.json"]

    struct Stamp: Equatable, Codable {
        let modified: Date
        let bytes: Int
        init?(_ url: URL) {
            guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  info.isRegularFile == true, let date = info.contentModificationDate, let size = info.fileSize else { return nil }
            modified = date
            bytes = size
        }
    }

    struct File: Codable {
        let path: String
        let source: URL
        let previous: Stamp?
        var staged: Stamp?
        var removed: Bool?
    }

    let package: URL
    let directory: URL
    private var original: [String: Stamp] = [:]
    private var local: [String: Stamp] = [:]
    private(set) var conflicts: Set<String> = []

    init(package: URL) throws {
        self.package = package
        directory = FileManager.default.temporaryDirectory.appending(path: "FilmStage-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try refresh()
    }

    static func files(at root: URL) -> [String: Stamp] {
        var files: [String: Stamp] = [:]
        for base in roots {
            let url = root.appending(path: base)
            if let stamp = Stamp(url) { files[base] = stamp; continue }
            guard let contents = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [
                .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey
            ]) else { continue }
            while let file = contents.nextObject() as? URL {
                if file.lastPathComponent == "node_modules" || [".job-", ".import-", ".motionswift-", ".export-"].contains(where: file.lastPathComponent.hasPrefix) ||
                    (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    contents.skipDescendants()
                    continue
                }
                if let stamp = Stamp(file) {
                    // Foundation may add /private to /var when enumerating.
                    // Derive the suffix by depth, never by the length of an alias.
                    let relative = file.pathComponents.suffix(contents.level).joined(separator: "/")
                    files[base + "/" + relative] = stamp
                }
            }
        }
        return files
    }

    mutating func refresh() throws {
        let current = Self.files(at: package)
        for path in Array(original.keys) where current[path] == nil {
            let destination = directory.appending(path: path)
            guard Self.absent(package.appending(path: path)) else { continue }
            if Stamp(destination) != local[path], !Self.absent(destination) {
                conflicts.insert(path)
                continue
            }
            if !Self.absent(destination) { try FileManager.default.removeItem(at: destination) }
            local[path] = nil
            original[path] = nil
        }
        for (path, stamp) in current where original[path] != stamp {
            let destination = directory.appending(path: path)
            guard Stamp(destination) == local[path] else {
                conflicts.insert(path)
                continue
            }
            try Self.copy(package.appending(path: path), to: destination)
            original[path] = stamp
            local[path] = Stamp(destination)
        }
    }

    mutating func resolve(keepDraft: Bool) throws {
        for path in conflicts {
            let saved = package.appending(path: path)
            let draft = directory.appending(path: path)
            let stamp = Stamp(saved)
            if !keepDraft {
                if stamp != nil { try Self.copy(saved, to: draft) }
                else if !Self.absent(draft) { try FileManager.default.removeItem(at: draft) }
                local[path] = Stamp(draft)
            }
            original[path] = stamp
        }
        conflicts.removeAll()
    }

    private static func absent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    func changes(excluding prefix: String? = nil) -> [File] {
        let current = Self.files(at: directory)
        var changes: [File] = current.compactMap { path, stamp in
            guard local[path] != stamp else { return nil }
            return File(path: path, source: directory.appending(path: path), previous: original[path], staged: stamp)
        }
        for path in local.keys where current[path] == nil {
            let url = directory.appending(path: path)
            guard Self.absent(url) else { continue }
            changes.append(File(path: path, source: url, previous: original[path], removed: true))
        }
        if let prefix { changes.removeAll { $0.path.hasPrefix(prefix) } }
        return changes
    }

    mutating func accept(_ files: [File]) {
        for file in files {
            original[file.path] = Stamp(package.appending(path: file.path))
            // A second edit may have landed while the first was in flight.
            local[file.path] = file.staged
        }
    }

    static func promote(_ files: [File], into root: URL, commit: () throws -> Void) throws {
        var paths = Set<String>()
        for file in files {
            let path = file.path
            guard paths.insert(path).inserted, roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }),
                  !path.utf8.contains(0), file.source.isFileURL else {
                throw RPCError.invalidParams("Invalid media import")
            }
            if file.removed == true {
                guard file.previous != nil else { throw RPCError.invalidParams("Missing original media stamp") }
            } else {
                let attributes = try file.source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink == false else {
                    throw RPCError.invalidParams("Expected a regular media file")
                }
                if let staged = file.staged, Stamp(file.source) != staged {
                    throw RPCError(-32020, "Staged media changed during import", data: .string(path))
                }
            }
            var destination = root
            for component in path.split(separator: "/") {
                destination.appendPathComponent(String(component))
                var info = stat()
                if lstat(destination.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK {
                    throw RPCError.invalidParams("Linked media destination")
                }
            }
            guard Stamp(destination) == file.previous else { throw RPCError(-32020, "media.conflict", data: .string(path)) }
        }
        // Keep old inodes available until the corresponding model save succeeds.
        // Roll back all earlier files if copying a later one or saving the rows fails.
        let manager = FileManager.default
        var replaced: [(URL, URL?)] = []
        do {
            for file in files {
                let url = root.appending(path: file.path)
                var backup: URL?
                if file.previous != nil {
                    let original = url.deletingLastPathComponent().appending(path: ".import-\(UUID())")
                    do { try manager.linkItem(at: url, to: original) }
                    catch { try manager.copyItem(at: url, to: original) }
                    backup = original
                } else if !absent(url) {
                    throw RPCError.invalidParams("Invalid media destination")
                }
                replaced.append((url, backup))
                if file.removed == true { try manager.removeItem(at: url) }
                else { try copy(file.source, to: url) }
            }
            try commit()
        } catch {
            for (url, backup) in replaced.reversed() {
                if let backup {
                    if rename(backup.path, url.path) == 0 { try? manager.removeItem(at: backup) }
                } else { try? manager.removeItem(at: url) }
            }
            throw error
        }
        for (_, backup) in replaced {
            if let backup { try? manager.removeItem(at: backup) }
        }
    }

    private static func copy(_ source: URL, to destination: URL) throws {
        let manager = FileManager.default
        let folder = destination.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appending(path: ".import-\(UUID())")
        defer { try? manager.removeItem(at: temporary) }
        // APFS clones are copy-on-write. A new inode also avoids changing any
        // file already referenced by an export or other preview window.
        try manager.copyItem(at: source, to: temporary)
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
