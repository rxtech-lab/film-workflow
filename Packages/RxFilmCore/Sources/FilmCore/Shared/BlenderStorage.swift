import CoreGraphics
import Foundation
import SwiftData
import VideoEditorCore

extension ProjectStorage {
    var blenderRoot: URL { absoluteURL(for: "Media/Blender") }

    func blenderFolder(for id: UUID) -> URL {
        blenderRoot.appendingPathComponent(id.uuidString)
    }

    /// A legacy RealityKit take keeps its imported movie until the first new render.
    func contains3DMovie(_ url: URL) -> Bool {
        guard url.pathExtension == "mov", FileManager.default.isReadableFile(atPath: url.path) else { return false }
        if containsBlenderFile(url) { return true }
        let path = MediaKind.imported.rawValue + "/" + url.lastPathComponent
        return relativePath(for: url) == path &&
            url.resolvingSymlinksInPath() == packageURL.resolvingSymlinksInPath().appendingPathComponent(path)
    }

    func containsBlenderFile(_ url: URL) -> Bool {
        guard let path = relativePath(for: url), path == "Media/Blender" || path.hasPrefix("Media/Blender/") else { return false }
        // resolvingSymlinksInPath can miss a linked parent when the final
        // directory does not exist yet. Check each existing component instead.
        var current = packageURL
        for component in path.split(separator: "/") {
            current.appendPathComponent(String(component))
            var info = stat()
            guard lstat(current.path, &info) == 0 else { return errno == ENOENT }
            if info.st_mode & S_IFMT == S_IFLNK { return false }
        }
        return true
    }

    /// A job never writes into the active movie. Staging on the package's
    /// volume lets publication rename even multi-GB movies without a copy.
    func blenderJob(_ id: UUID) throws -> URL {
        let directory = blenderRoot.appendingPathComponent(".job-" + id.uuidString)
        guard containsBlenderFile(directory) else { throw BlenderFailure("Invalid 3D film media folder.") }
        try FileManager.default.createDirectory(at: blenderRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    /// Resolvers and running exports retain their ProjectStorage. Keep a shared
    /// lock for that lifetime. Only a fresh, exclusive opener may collect old
    /// generations, including output orphaned between rename and commit.
    @MainActor func recoverBlenderMedia(context: ModelContext) {
        guard blenderLease == nil else { return }
        let fm = FileManager.default
        guard containsBlenderFile(blenderRoot),
              (try? fm.createDirectory(at: blenderRoot, withIntermediateDirectories: true)) != nil else { return }
        let fd = open(blenderRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return }
        let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        blenderLease = lease
        guard flock(lease.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = flock(lease.fileDescriptor, LOCK_SH)
            return
        }
        defer { _ = flock(lease.fileDescriptor, LOCK_SH) }
        func contents(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isSymbolicLinkKey]))?.filter {
                (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
            } ?? []
        }
        let folders = contents(blenderRoot)
        guard !folders.isEmpty, let assets = try? context.fetch(FetchDescriptor<ImportedAsset>()),
              !assets.contains(where: { $0.isBlender && $0.blenderLink == nil }) else { return }
        var referenced = Set(assets.flatMap {
            [$0.relativePath, $0.thumbnailFilePath, $0.blenderLink?.movie?.relativePath, $0.blenderLink?.managedSource?.relativePath]
                + ($0.blenderLink?.translations ?? []).map(\.movie?.relativePath)
        }.compactMap { $0 })
        // An older version may have been imported separately as referenced
        // footage. Its bookmark can follow a renamed or moved film package.
        func retainReference(_ url: URL) {
            if let path = relativePath(for: url) { referenced.insert(path) }
            // An ordinary import can also point to an alias outside the
            // package. Keep its target even when the user linked a symlink.
            if let path = relativePath(for: url.resolvingSymlinksInPath()) { referenced.insert(path) }
        }
        for asset in assets where asset.isReferenced {
            if !asset.originalPath.isEmpty { retainReference(URL(fileURLWithPath: asset.originalPath)) }
            var stale = false
            if let bookmark = asset.bookmarkData,
               let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                  bookmarkDataIsStale: &stale) {
                retainReference(url)
            }
        }
        for folder in folders where folder.hasDirectoryPath {
            let name = folder.lastPathComponent
            if name.hasPrefix(".job-"), UUID(uuidString: String(name.dropFirst(5))) != nil {
                guard !referenced.contains(where: { $0.hasPrefix("Media/Blender/\(name)/") }) else { continue }
                try? fm.removeItem(at: folder)
                continue
            }
            guard UUID(uuidString: name) != nil else { continue }
            for sub in contents(folder) {
                if sub.lastPathComponent == "Thumbnail.jpg", !sub.hasDirectoryPath,
                   let path = relativePath(for: sub), !referenced.contains(path) {
                    try? fm.removeItem(at: sub)
                }
                if sub.lastPathComponent == "Sources", sub.hasDirectoryPath {
                    for file in contents(sub) where !file.hasDirectoryPath && file.isBlenderProject {
                        guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                              let path = relativePath(for: file), !referenced.contains(path) else { continue }
                        try? fm.removeItem(at: file)
                        let cache = file.deletingPathExtension().appendingPathExtension("json")
                        if containsBlenderFile(cache), BlenderFingerprint(cache) != nil {
                            try? fm.removeItem(at: cache)
                        }
                    }
                }
                guard sub.lastPathComponent == "Renders", sub.hasDirectoryPath else { continue }
                for file in contents(sub) where !file.hasDirectoryPath && ["mov", "jpg"].contains(file.pathExtension) {
                    guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                          let path = relativePath(for: file), !referenced.contains(path) else { continue }
                    try? fm.removeItem(at: file)
                }
            }
        }
    }
}
