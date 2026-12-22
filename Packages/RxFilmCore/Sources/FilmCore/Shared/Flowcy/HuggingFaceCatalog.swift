import CryptoKit
import Foundation

nonisolated struct HubModelPackage: Codable, ModelPackage, Identifiable {
    let repository: String
    let revision: String
    let files: [LocalModelFile]
    let task: String?
    var variant: String? = nil
    /// Offline snapshots have a local fingerprint instead of a Hub commit.
    var importedFrom: String? = nil
    var pipelineClass: String? = nil
    var license: String? = nil

    /// A split GGUF is a single choice. Always include every shard and
    /// companion file, including projection weights and the VAE.
    var variants: [HubModelPackage] {
        let alternatives = files.filter {
            let path = $0.path.lowercased()
            return path.hasSuffix(".gguf") && !path.contains("mmproj") && !path.contains("vae/")
                && !path.contains("text_encoder") && !path.contains("clip_")
        }
        let groups = Dictionary(grouping: alternatives) { file in
            file.path.replacingOccurrences(of: #"-[0-9]{5}-of-[0-9]{5}\.gguf$"#, with: ".gguf", options: .regularExpression)
        }
        guard groups.count > 1 else { return [self] }
        let names = Set(alternatives.map(\.path))
        let companions = files.filter { !names.contains($0.path) }
        return groups.map { key, parts in
            HubModelPackage(repository: repository, revision: revision, files: parts + companions, task: task, variant: key)
        }.sorted { $0.downloadSize < $1.downloadSize }
    }

    var id: String {
        (importedFrom == nil ? "hf-" : "local-") + SHA256.hash(data: Data((repository + "@" + revision + (variant.map { "#" + $0 } ?? "")).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    var runtimeVersion: String { videoModel?.runtimeVersion ?? "download-only" }
    var displayName: String { variant.map { repository + " · " + $0 } ?? repository }

    static func isRevision(_ value: String) -> Bool {
        value.count == 40 && value.allSatisfy(\.isHexDigit)
    }

    static func validRepo(_ id: String) -> Bool {
        let parts = id.components(separatedBy: "/")
        return (1...2).contains(parts.count) && parts.allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("..") &&
            $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        }
    }

    func validate() throws {
        guard Self.isRevision(revision), importedFrom != nil || Self.validRepo(repository) else { throw CatalogError.invalid }
        guard files.allSatisfy({ $0.digest.count == ($0.gitBlobID == nil ? 64 : 40) && $0.digest.allSatisfy(\.isHexDigit) }) else {
            throw CatalogError.invalid
        }
        try Self.validateLayout(files.map { ($0.path, $0.size) })
    }

    static func validateLayout(_ files: [(path: String, size: Int64)]) throws {
        guard !files.isEmpty else { throw CatalogError.invalid }
        var paths = Set<String>()
        var total: Int64 = 0
        for file in files {
            let parts = file.path.components(separatedBy: "/")
            guard parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\\") && !$0.contains(":") &&
                !$0.hasSuffix(".part") && $0.rangeOfCharacter(from: .controlCharacters) == nil }),
                paths.insert(file.path.lowercased()).inserted,
                file.size > 0, file.size <= 10_000_000_000_000 - total else { throw CatalogError.invalid }
            total += file.size
        }
        for path in paths {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                guard !paths.contains(parent) else { throw CatalogError.invalid }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
    }
}

nonisolated enum CatalogError: LocalizedError {
    case invalid, noWeights, restricted, missing
    var errorDescription: String? {
        switch self {
        case .invalid: "The repository contains an unsafe path or incomplete file metadata."
        case .noWeights: "No downloadable model weights were found in this repository."
        case .restricted: "This repository requires access. Choose a public Hugging Face model."
        case .missing: "Hugging Face couldn’t find this repository."
        }
    }
}

nonisolated enum HuggingFaceCatalog {
    struct Result: Decodable, Identifiable, Hashable {
        let id: String
        let pipeline_tag: String?
        let downloads: Int?
    }

    private struct Metadata: Decodable {
        struct CardData: Decodable {
            let license: String?

            // A model author can supply more than one license in the YAML.
            init(from decoder: Decoder) throws {
                enum Key: CodingKey { case license }
                let fields = try? decoder.container(keyedBy: Key.self)
                license = (try? fields?.decode(String.self, forKey: .license))
                    ?? (try? fields?.decode([String].self, forKey: .license).joined(separator: ", "))
            }
        }
        struct Entry: Decodable {
            struct LFS: Decodable { let sha256: String }
            let rfilename: String
            let size: Int64?
            let blobId: String?
            let lfs: LFS?
        }
        let id: String
        let sha: String
        let pipeline_tag: String?
        let downloads: Int?
        let likes: Int?
        let library_name: String?
        let cardData: CardData?
        let siblings: [Entry]
        let tags: [String]?
    }

    /// Browsing a card doesn't require a supported weight format.
    struct ModelCard {
        let repository: String
        let revision: String
        let task: String?
        let downloads: Int?
        let likes: Int?
        let library: String?
        let license: String?
        let readmePath: String?
        let package: HubModelPackage?

        var url: URL { base.appending(path: repository) }
        var contentURL: URL { url.appending(path: "resolve/\(revision)", directoryHint: .isDirectory) }

        func readme() async throws -> String? {
            guard let readmePath else { return nil }
            let data = try await request(url.appending(path: "raw/\(revision)/\(readmePath)"))
            guard let source = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
            return HuggingFaceCatalog.readmeBody(source).map(HuggingFaceCatalog.displayMarkdown)
        }
    }

    static func readmeBody(_ source: String) -> String? {
        var body = source.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // The Hub exposes the YAML front matter separately as cardData.
        if body.hasPrefix("---\n"), let end = body.firstRange(of: #/\n---[ \t]*(?:\n|$)/#) {
            body = body[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return body.isEmpty ? nil : body
    }

    // Some model cards use HTML for their banner. Preserve the labels
    // without embedding an HTML renderer or changing fenced examples.
    static func displayMarkdown(_ body: String) -> String {
        var fenced = false
        return body.components(separatedBy: "\n").map { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fenced.toggle()
                return line
            }
            guard !fenced, !line.contains("`"), line.contains("<") || line.contains("&nbsp") else { return line }
            return line.replacingOccurrences(of: #"(?i)</?(?:p|img|a|b|br|be|strong|div|span|center|h[1-6])\b[^>]*>"#,
                                             with: "", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;?", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }

    static let base = URL(string: "https://huggingface.co")!
    static func repositoryID(_ text: String) -> String? {
        var id = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.hasPrefix("https://huggingface.co/"), let url = URL(string: id) {
            id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return id.contains("/") && HubModelPackage.validRepo(id) ? id : nil
    }

    struct Category: Decodable, Identifiable {
        let id: String
        let label: String
    }

    static func categories() async throws -> [Category] {
        struct Tags: Decodable { let pipeline_tag: [Category] }
        let data = try await request(base.appending(path: "api/models-tags-by-type"))
        return try JSONDecoder().decode(Tags.self, from: data).pipeline_tag.sorted { $0.label < $1.label }
    }

    struct Page {
        let models: [Result]
        let cursor: String?
    }

    static func nextCursor(_ link: String?) -> String? {
        // Rebuild the URL from our own query. The server provides only a cursor.
        for part in (link ?? "").split(separator: ",") where part.contains(#"rel="next""#) {
            guard let start = part.firstIndex(of: "<"), let end = part.firstIndex(of: ">"), start < end,
                  let url = URLComponents(string: String(part[part.index(after: start)..<end])),
                  url.scheme == "https", url.host == base.host, url.path == "/api/models" else { continue }
            return url.queryItems?.first { $0.name == "cursor" }?.value
        }
        return nil
    }

    static func search(_ query: String, task: String, cursor: String? = nil) async throws -> Page {
        var items = [URLQueryItem(name: "sort", value: "downloads"), URLQueryItem(name: "limit", value: "50")]
        if !task.isEmpty { items.append(.init(name: "pipeline_tag", value: task)) }
        if !query.isEmpty { items.append(.init(name: "search", value: query)) }
        if let cursor { items.append(.init(name: "cursor", value: cursor)) }
        let (data, response) = try await fetch(base.appending(path: "api/models").appending(queryItems: items))
        let models = try JSONDecoder().decode([Result].self, from: data).filter { HubModelPackage.validRepo($0.id) }
        let next = nextCursor(response.value(forHTTPHeaderField: "Link"))
        return Page(models: models, cursor: next == cursor ? nil : next)
    }

    static func package(_ repo: String) async throws -> HubModelPackage {
        guard let package = try await modelCard(repo).package else { throw CatalogError.noWeights }
        return package
    }

    static func modelCard(_ repo: String) async throws -> ModelCard {
        guard HubModelPackage.validRepo(repo) else { throw CatalogError.invalid }
        let url = base.appending(path: "api/models").appending(path: repo).appending(queryItems: [.init(name: "blobs", value: "true")])
        return try parseCard(await request(url))
    }

    static let weights = Set(["safetensors", "gguf", "bin", "pt", "pth", "ckpt", "onnx", "h5", "tflite", "mlmodel", "npz", "msgpack", "sft", "ggml"])

    static func parse(_ data: Data) throws -> HubModelPackage {
        guard let package = try parseCard(data).package else { throw CatalogError.noWeights }
        return package
    }

    static func parseCard(_ data: Data) throws -> ModelCard {
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        guard HubModelPackage.validRepo(metadata.id), HubModelPackage.isRevision(metadata.sha) else { throw CatalogError.invalid }
        let readme = metadata.siblings.first { $0.rfilename.lowercased() == "readme.md" }
        let package: HubModelPackage?
        do { package = try parsePackage(metadata) }
        catch CatalogError.noWeights { package = nil }
        return ModelCard(repository: metadata.id, revision: metadata.sha, task: metadata.pipeline_tag,
                         downloads: metadata.downloads, likes: metadata.likes, library: metadata.library_name,
                         license: metadata.cardData?.license, readmePath: readme?.rfilename, package: package)
    }

    private static func parsePackage(_ metadata: Metadata) throws -> HubModelPackage {
        if let video = LocalVideoModelCatalog.bundled.first(where: {
            $0.repository.lowercased() == metadata.id.lowercased() && $0.revision == metadata.sha
        }) {
            return HubModelPackage(repository: video.repository, revision: video.revision, files: video.files, task: metadata.pipeline_tag)
        }
        let excluded = Set(["md", "png", "jpg", "jpeg", "gif", "webp", "pdf", "mp4", "mov", "webm", "wav", "mp3", "py", "sh", "js", "ipynb"])
        let files = try metadata.siblings.compactMap { entry -> LocalModelFile? in
            let path = entry.rfilename
            let ext = (path as NSString).pathExtension.lowercased()
            guard !excluded.contains(ext), !path.split(separator: "/").contains(where: { $0.hasPrefix(".") && $0 != ".." && $0 != "." }), entry.size != 0 else { return nil }
            guard let size = entry.size, let digest = entry.lfs?.sha256 ?? entry.blobId else { throw CatalogError.invalid }
            return LocalModelFile(path: path, size: size, sha256: entry.lfs?.sha256 ?? "",
                                  component: weights.contains(ext) ? .generator : .configuration,
                                  gitBlobID: entry.lfs == nil ? digest : nil)
        }
        guard files.contains(where: { $0.component == .generator }) else { throw CatalogError.noWeights }
        let pipeline = metadata.tags?.first { $0.hasPrefix("diffusers:") }.map { String($0.dropFirst("diffusers:".count)) }
        let package = HubModelPackage(repository: metadata.id, revision: metadata.sha, files: files,
                                      task: metadata.pipeline_tag, pipelineClass: pipeline, license: metadata.cardData?.license)
        try package.validate()
        return package
    }

    private static func request(_ url: URL) async throws -> Data {
        try await fetch(url).0
    }

    private static func fetch(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.url?.host == base.host, http.url?.scheme == "https" else { throw CatalogError.invalid }
        switch http.statusCode {
        case 200: return (data, http)
        case 401, 403: throw CatalogError.restricted
        case 404: throw CatalogError.missing
        default: throw LocalModelDownloadError.httpStatus(http.statusCode)
        }
    }
}
