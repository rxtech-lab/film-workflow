import Foundation

/// The UMT5 tokenizer as configured by Wan's `google/umt5-xxl/tokenizer.json`:
/// added (special) tokens, a `" {2,}" → " "` normalizer, a Metaspace
/// pre-tokenizer (`▁`, prefix always added), a Unigram model with Viterbi
/// segmentation, and `</s>` appended. Mirrors Hugging Face `tokenizers`,
/// which the reference implementation uses.
public struct UnigramTokenizer: Sendable {
    public let padID: Int
    public let eosID: Int
    let unkID: Int
    private let pieces: [String: (id: Int, score: Double)]
    private let maxPieceLength: Int
    private let unkScore: Double
    /// Special tokens matched verbatim before normalization, longest first.
    private let addedTokens: [(content: [Unicode.Scalar], id: Int)]

    private static let space: Unicode.Scalar = "\u{2581}"

    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = json["model"] as? [String: Any],
              (model["type"] as? String) == "Unigram",
              let vocab = model["vocab"] as? [[Any]] else {
            throw WanLoadError.unreadable("tokenizer.json is not a Unigram tokenizer")
        }
        var pieces: [String: (Int, Double)] = [:]
        pieces.reserveCapacity(vocab.count)
        var maxLength = 1
        var minScore = Double.infinity
        for (id, entry) in vocab.enumerated() {
            guard entry.count == 2, let piece = entry[0] as? String, let score = (entry[1] as? NSNumber)?.doubleValue else { continue }
            if pieces[piece] == nil { pieces[piece] = (id, score) }
            maxLength = max(maxLength, piece.unicodeScalars.count)
            minScore = min(minScore, score)
        }
        self.pieces = pieces
        self.maxPieceLength = maxLength
        self.unkID = (model["unk_id"] as? Int) ?? 2
        // tokenizers: unk_score = min_score - K_UNK_PENALTY (10).
        self.unkScore = minScore - 10
        let added = (json["added_tokens"] as? [[String: Any]]) ?? []
        self.addedTokens = added.compactMap { token in
            guard let content = token["content"] as? String, let id = token["id"] as? Int, !content.isEmpty else { return nil }
            return (Array(content.unicodeScalars), id)
        }.sorted { $0.content.count > $1.content.count }
        self.padID = pieces["<pad>"]?.0 ?? 0
        self.eosID = pieces["</s>"]?.0 ?? 1
    }

    /// Token ids for `text`, with `</s>` appended (no padding or truncation).
    public func encode(_ text: String) -> [Int] {
        var ids: [Int] = []
        for segment in splitAddedTokens(Array(text.unicodeScalars)) {
            switch segment {
            case .special(let id): ids.append(id)
            case .text(let scalars): ids.append(contentsOf: encodeText(scalars))
            }
        }
        ids.append(eosID)
        return ids
    }

    private enum Segment { case special(Int), text([Unicode.Scalar]) }

    private func splitAddedTokens(_ scalars: [Unicode.Scalar]) -> [Segment] {
        var segments: [Segment] = []
        var current: [Unicode.Scalar] = []
        var i = 0
        outer: while i < scalars.count {
            for token in addedTokens where token.content.count <= scalars.count - i {
                if Array(scalars[i..<(i + token.content.count)]) == token.content {
                    if !current.isEmpty { segments.append(.text(current)); current = [] }
                    segments.append(.special(token.id))
                    i += token.content.count
                    continue outer
                }
            }
            current.append(scalars[i])
            i += 1
        }
        if !current.isEmpty { segments.append(.text(current)) }
        return segments
    }

    private func encodeText(_ input: [Unicode.Scalar]) -> [Int] {
        // Normalizer: runs of two or more spaces become one.
        var normalized: [Unicode.Scalar] = []
        for scalar in input {
            if scalar == " ", normalized.last == " " { continue }
            normalized.append(scalar)
        }
        guard !normalized.isEmpty else { return [] }
        // Metaspace: spaces → ▁, always prefixed, split before each ▁.
        var replaced = normalized.map { $0 == " " ? Self.space : $0 }
        if replaced.first != Self.space { replaced.insert(Self.space, at: 0) }
        var words: [[Unicode.Scalar]] = []
        var word: [Unicode.Scalar] = []
        for scalar in replaced {
            if scalar == Self.space, !word.isEmpty { words.append(word); word = [] }
            word.append(scalar)
        }
        if !word.isEmpty { words.append(word) }
        return words.flatMap(viterbi)
    }

    /// Best segmentation by total piece score, scanning starts in order and
    /// lengths shortest-first with strict improvement, as `tokenizers` does.
    /// A position with no single-character piece gets an `<unk>` edge;
    /// consecutive unknowns are fused.
    private func viterbi(_ word: [Unicode.Scalar]) -> [Int] {
        let n = word.count
        var best = [Double](repeating: -.infinity, count: n + 1)
        var back = [(start: Int, id: Int)](repeating: (-1, 0), count: n + 1)
        best[0] = 0
        for start in 0..<n where best[start] > -.infinity {
            var hasSingle = false
            var piece = String.UnicodeScalarView()
            for length in 1...min(maxPieceLength, n - start) {
                piece.append(word[start + length - 1])
                guard let match = pieces[String(piece)] else { continue }
                if length == 1 { hasSingle = true }
                let score = best[start] + match.score
                if back[start + length].start < 0 || score > best[start + length] {
                    best[start + length] = score
                    back[start + length] = (start, match.id)
                }
            }
            if !hasSingle {
                let score = best[start] + unkScore
                if back[start + 1].start < 0 || score > best[start + 1] {
                    best[start + 1] = score
                    back[start + 1] = (start, unkID)
                }
            }
        }
        var ids: [Int] = []
        var position = n
        while position > 0 {
            let step = back[position]
            if step.id == unkID, ids.last == unkID {
                // fuse_unk: consecutive unknowns collapse into one.
            } else {
                ids.append(step.id)
            }
            position = step.start
        }
        return ids.reversed()
    }
}
