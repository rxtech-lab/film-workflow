import AppKit
import CryptoKit
import Foundation

/// A projection of Lyric Studio's library.json. Keep the original JSON for writes
/// because Lyric Studio also stores runtime mappings, readiness and sample metadata.
nonisolated struct LyricStudioModel: Decodable, Identifiable, Equatable, Sendable {
    struct Ref: Decodable, Equatable {
        let repo: String
        let revision: String?
        let variant: String?
    }

    struct Entry: Decodable, Equatable {
        let path: String
        let origin: String?
        let sha256: String?
        let size: Int64?

        var blob: String {
            if let sha256 { return sha256 }
            let hash = SHA256.hash(data: Data(((origin ?? "") + "/" + path).utf8))
            return "git-" + hash.prefix(16).map { String(format: "%02x", $0) }.joined()
        }
    }

    let ref: Ref
    let title: String?
    let installed: Bool
    let files: [Entry]

    var id: String { "\(ref.repo)@\(ref.revision ?? "")#\(ref.variant ?? "")" }
    var name: String { title ?? ref.variant ?? ref.repo }
    var digest: String { SHA256.hash(data: Data(id.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined() }

    static func read(in directory: URL) throws -> [Self] {
        try JSONDecoder().decode([Self].self, from: Data(contentsOf: directory.appending(path: "library.json")))
    }
}

actor LyricStudioLibrary {
    static let shared = LyricStudioLibrary(directory: SharedModelStorage.root.appending(path: "LyricStudio"))

    struct Download: Identifiable, Sendable {
        let model: LyricStudioModel
        let bytes: Int64
        var id: String { model.id }
    }

    nonisolated enum Failure: LocalizedError {
        case running, changed, unsafe
        var errorDescription: String? {
            switch self {
            case .running: String(localized: "Quit Lyric Studio before deleting its model, then try again.")
            case .changed: String(localized: "The Lyric Studio library changed. Review the model and try again.")
            case .unsafe: String(localized: "The Lyric Studio library contains an invalid file reference.")
            }
        }
    }

    private let directory: URL
    private let isRunning: @Sendable () -> Bool

    init(directory: URL, isRunning: @escaping @Sendable () -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "app.rxlab.LyricStudio").isEmpty
    }) {
        self.directory = directory
        self.isRunning = isRunning
    }

    func downloads() throws -> [Download] {
        guard FileManager.default.fileExists(atPath: directory.appending(path: "library.json").path) else { return [] }
        let blobs = directory.appending(path: "blobs")
        return try LyricStudioModel.read(in: directory).filter(\.installed).map { model in
            let bytes = Set(model.files.map(\.blob)).reduce(Int64(0)) {
                $0 + HuggingFaceDownloader.fileSize(blobs.appending(component: $1))
            }
            return Download(model: model, bytes: bytes)
        }
    }

    func remove(_ model: LyricStudioModel) throws {
        // Lyric Studio keeps an in-memory index and would overwrite external edits on save.
        guard !isRunning() else { throw Failure.running }
        let fm = FileManager.default
        let index = directory.appending(path: "library.json")
        let original = try Data(contentsOf: index)
        var records = try JSONDecoder().decode([LyricStudioModel].self, from: original)
        guard model.installed, let position = records.firstIndex(of: model),
              records.count(where: { $0.id == model.id }) == 1,
              var json = try JSONSerialization.jsonObject(with: original) as? [[String: Any]] else {
            throw Failure.changed
        }
        guard model.ref.revision != nil, model.ref.variant != nil,
              records.allSatisfy({ record in record.files.allSatisfy { entry in
                  guard let key = entry.sha256 else { return true }
                  return key.count == 64 && key.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
              } }) else { throw Failure.unsafe }
        records.remove(at: position)
        json.remove(at: position)
        let updated = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let shared = Set(records.flatMap { $0.files.map(\.blob) })
        let unique = Set(model.files.map(\.blob)).subtracting(shared)
        let key = model.digest
        var paths = ["prepared/\(key)", "cards/\(key).md", "cards/\(key).config.json",
                     "samples/\(key).mp4", "samples/\(key).png"]
        for blob in unique {
            paths += ["blobs/\(blob)", "blobs/\(blob).ok", "blobs/\(blob).part"]
        }

        // Never traverse a redirected store. Leaf names are derived only from digests.
        for url in [directory, index] + ["prepared", "cards", "samples", "blobs"].map({ directory.appending(path: $0) }) {
            if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil { throw Failure.unsafe }
        }

        // Stage same-volume moves so an index write failure can be rolled back.
        let staging = directory.appending(path: ".removing-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        var moved: [(URL, URL)] = []
        do {
            for path in paths {
                let source = directory.appending(path: path)
                guard fm.fileExists(atPath: source.path) else { continue }
                let target = staging.appending(component: String(moved.count))
                try fm.moveItem(at: source, to: target)
                moved.append((source, target))
            }
            guard !isRunning(), try Data(contentsOf: index) == original else { throw Failure.changed }
            try updated.write(to: index, options: .atomic)
        } catch {
            for (source, target) in moved.reversed() { try fm.moveItem(at: target, to: source) }
            try? fm.removeItem(at: staging)
            throw error
        }
        try fm.removeItem(at: staging)
    }
}
