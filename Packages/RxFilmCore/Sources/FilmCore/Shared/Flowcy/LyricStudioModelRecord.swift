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
