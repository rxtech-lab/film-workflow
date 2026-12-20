import CryptoKit
import Foundation

/// Read-only inputs. Only regular files are copied into Film Studio's private install.
nonisolated struct LocalModelSource: Identifiable, Sendable {
    struct File: Sendable {
        let path: String
        let url: URL
        let size: Int64
        let digest: String?
        var component: LocalModelComponent {
            HuggingFaceCatalog.weights.contains((path as NSString).pathExtension.lowercased()) ? .generator : .configuration
        }
    }

    let name: String
    let provider: String
    let files: [File]
    let video: LocalVideoModelDescriptor?
    let pipelineClass: String?
    let videoTask: String?
    let id: String
    var size: Int64 { files.reduce(0) { $0 + $1.size } }

    enum Failure: LocalizedError {
        case incompatible(String), duplicate, invalidFile(String)
        var errorDescription: String? {
            switch self {
            case .incompatible(let path): String(localized: "This model needs a matching copy of \(path). Choose the complete model folder.")
            case .duplicate: String(localized: "This model is already in the library or has a download in progress.")
            case .invalidFile(let path): String(localized: "Couldn’t verify \(path). Check that the download is complete.")
            }
        }
    }

    private static let companions = Set(["json", "model", "txt", "tiktoken", "vocab", "jinja", "yaml", "yml"])
    private static func include(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return path.hasPrefix("process_checkpoint/pose2d/vitpose_h_wholebody.onnx/") || HuggingFaceCatalog.weights.contains(ext) || companions.contains(ext) || path == "LICENSE"
    }

    /// Resolve Hub's snapshot links, but never follow a link outside the
    /// selected directory or the two Hub blob stores.
    private static func file(_ path: String, url: URL, under root: URL, digest: String? = nil) throws -> File {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(root.resolvingSymlinksInPath().standardizedFileURL.path + "/"),
              let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0 else {
            throw Failure.invalidFile(path)
        }
        return File(path: path, url: resolved, size: Int64(size), digest: digest)
    }

    init(name: String, provider: String, files: [File], catalog: [LocalVideoModelDescriptor] = LocalVideoModelCatalog.bundled) throws {
        guard !files.isEmpty else { throw CatalogError.noWeights }
        let entries = files.sorted { $0.path < $1.path }
        try HubModelPackage.validateLayout(entries.map { ($0.path, $0.size) })
        guard entries.contains(where: { $0.component == .generator }) else { throw CatalogError.noWeights }
        self.id = provider + "/" + name + "/" + entries.map { $0.url.path }.joined(separator: "\0")
        self.name = name
        self.provider = provider
        let paths = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
        func metadata(_ path: String) -> [String: Any]? {
            guard let file = paths[path], file.size <= 1_048_576,
                  let data = try? Data(contentsOf: file.url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        let pipeline = metadata("model_index.json")?["_class_name"] as? String
        self.pipelineClass = pipeline
        var task = HubModelPackage.videoTask(for: pipeline)
        if task == nil, pipeline != nil, let vae = metadata("vae/config.json"),
           vae.keys.contains(where: { $0.contains("temporal") }) {
            task = paths["image_encoder/config.json"] == nil ? "text-to-video" : "image-to-video"
        }
        self.videoTask = task
        let video = catalog.first { model in
            model.repository.lowercased() == name.lowercased() ||
            model.files.allSatisfy { paths[$0.path]?.size == $0.size }
        }
        self.video = video
        if let video {
            self.files = try video.files.map { expected in
                guard let input = paths[expected.path], input.size == expected.size else {
                    throw Failure.incompatible(expected.path)
                }
                return File(path: input.path, url: input.url, size: input.size, digest: expected.digest)
            }
        } else {
            self.files = entries
        }
    }

    static func folder(_ url: URL, name: String? = nil, provider: String = "Finder") throws -> Self {
        let folder = url.resolvingSymlinksInPath().standardizedFileURL
        let parent = folder.deletingLastPathComponent()
        let snapshot = parent.lastPathComponent == "snapshots" && HubModelPackage.isRevision(folder.lastPathComponent)
        let repository = parent.deletingLastPathComponent()
        let blobs = repository.appending(path: "blobs")
        let sharedBlobs = repository.deletingLastPathComponent().appending(path: "blobs")
        guard let contents = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw Failure.invalidFile(folder.lastPathComponent)
        }
        var files: [File] = []
        while let url = contents.nextObject() as? URL {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory != true else { continue }
            let path = url.pathComponents.suffix(contents.level).joined(separator: "/")
            guard include(path) else { continue }
            if snapshot && values.isSymbolicLink == true {
                // A repository blob can itself link to a shared cache keyed
                // by a different hash. The first link holds the Hub digest.
                let link = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                let blob = (link as NSString).lastPathComponent
                let digest = blob.count == 64 ? blob : nil
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL
                let shared = resolved.path.hasPrefix(sharedBlobs.resolvingSymlinksInPath().standardizedFileURL.path + "/")
                files.append(try file(path, url: url, under: shared ? sharedBlobs : blobs, digest: digest))
            } else {
                files.append(try file(path, url: url, under: folder))
            }
        }
        return try Self(name: name ?? folder.lastPathComponent, provider: provider, files: files)
    }

    private struct RxIndex: Decodable {
        struct Model: Decodable { let repoID: String; let files: [String] }
        let installed: [Model]
    }

    static func discover(root: URL = SharedModelStorage.root,
                         hub: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/huggingface/hub")) -> [Self] {
        let rx = root.appending(path: "RxCode")
        let lyrics = root.appending(path: "LyricStudio")
        var results: [Self] = []
        if let data = try? Data(contentsOf: rx.appending(path: "models.json")),
           let index = try? JSONDecoder().decode(RxIndex.self, from: data) {
            for item in index.installed where HubModelPackage.validRepo(item.repoID) {
                let repo = rx.appending(component: item.repoID.replacingOccurrences(of: "/", with: "__"))
                if let files = try? item.files.filter(include).map({ try file($0, url: repo.appending(path: $0), under: repo) }),
                   let source = try? Self(name: item.repoID, provider: "RxCode", files: files) {
                    results.append(source)
                }
            }
        }
        if let index = try? LyricStudioModel.read(in: lyrics) {
            let blobs = lyrics.appending(path: "blobs")
            for item in index where item.installed && HubModelPackage.validRepo(item.ref.repo) {
                let files = try? item.files.filter { include($0.path) }.map { entry in
                    let file = try file(entry.path, url: blobs.appending(component: entry.blob), under: blobs, digest: entry.sha256)
                    if let size = entry.size, size != file.size { throw Failure.invalidFile(entry.path) }
                    return file
                }
                if let files, let source = try? Self(name: item.ref.repo, provider: "Lyric Studio", files: files) {
                    results.append(source)
                }
            }
        }
        let fm = FileManager.default
        for repo in (try? fm.contentsOfDirectory(at: hub, includingPropertiesForKeys: nil)) ?? [] where repo.lastPathComponent.hasPrefix("models--") {
            let name = repo.lastPathComponent.dropFirst(8).replacingOccurrences(of: "--", with: "/")
            let snapshots = repo.appending(path: "snapshots")
            for revision in (try? fm.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)) ?? [] where HubModelPackage.isRevision(revision.lastPathComponent) {
                if let source = try? folder(revision, name: name, provider: "Hugging Face") { results.append(source) }
            }
        }
        var seen = Set<String>()
        return results.filter { seen.insert($0.id).inserted }.sorted { ($0.provider, $0.name) < ($1.provider, $1.name) }
    }

    /// Copy into an unpublished directory. APFS clones share blocks until
    /// either app changes a file. Hash the snapshot, never the mutable source.
    nonisolated func prepare(at staging: URL, progress: @escaping @Sendable (LocalModelVerifyProgress) -> Void) throws -> any ModelPackage {
        let fm = FileManager.default
        let total = size
        var metadata: [LocalModelFile] = []
        var fingerprint = SHA256()
        var done: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let destination = staging.appending(path: file.path)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            progress(.init(verifiedBytes: done, totalBytes: total, currentFile: file.path))
            if clonefile(file.url.path, destination.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                try fm.copyItem(at: file.url, to: destination)
            }
            guard try destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  HuggingFaceDownloader.fileSize(destination) == file.size else { throw Failure.invalidFile(file.path) }
            var lastReport: Int64 = 0
            let hash = try FileHasher.sha256(of: destination) { count in
                if count - lastReport >= 64 << 20 {
                    lastReport = count
                    progress(.init(verifiedBytes: done + count, totalBytes: total, currentFile: file.path))
                }
            }
            if let digest = file.digest {
                let actual = digest.count == 40 ? try FileHasher.gitBlob(of: destination) : hash
                guard actual == digest else { throw Failure.invalidFile(file.path) }
            }
            fingerprint.update(data: Data((file.path + "\0" + hash).utf8))
            metadata.append(LocalModelFile(path: file.path, size: file.size, sha256: hash,
                component: file.component))
            done += file.size
        }
        if let video { return video }
        let revision = fingerprint.finalize().prefix(20).map { String(format: "%02x", $0) }.joined()
        let package = HubModelPackage(repository: name, revision: revision, files: metadata, task: videoTask, importedFrom: provider, pipelineClass: pipelineClass)
        try package.validate()
        return package
    }
}
