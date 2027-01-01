import CoreImage
import Foundation
import Observation

/// Makes the part of a composition that has been written so far complete enough to
/// draw: it ends at the last finished element and closes everything still open.
nonisolated enum BroadcastSketchSource {
    struct Draft: Equatable, Sendable {
        /// How much of the answer it covers.
        let end: Int
        let source: String
    }

    private enum Frame {
        /// `ternaries` counts conditions still waiting for their other branch.
        case code(close: String, ternaries: Int)
        case tag(String), element(String), template

        var closing: String {
            switch self {
            case .code(let close, let ternaries): String(repeating: " : null", count: ternaries) + close
            case .tag: "/>"
            case .element(let name): "</\(name)>"
            case .template: "`"
            }
        }
    }

    /// The newest drafts first. An older one can still work where the newest can't be compiled.
    static func drafts(of answer: String, limit: Int = 3) -> [Draft] {
        var body = Substring(answer)
        if let open = body.range(of: "```") {
            guard let line = body[open.upperBound...].firstIndex(where: \.isNewline) else { return [] }
            body = body[line...]
            if let close = body.range(of: "```") { body = body[..<close.lowerBound] }
        }
        guard let component = body.range(of: #"\bexport\s+(const|function)\s+MyComposition\b"#, options: .regularExpression) else { return [] }
        let first = body[..<component.upperBound].utf8.count
        let text = Array(body.utf8)
        return cuts(in: text).filter { $0.end > first }.suffix(limit).reversed().map { cut in
            Draft(end: cut.end, source: finish(String(decoding: text[..<cut.end], as: UTF8.self) + cut.closing))
        }
    }

    private static func finish(_ source: String) -> String {
        var source = source
        if !source.contains("COMPOSITION_DURATION_IN_FRAMES") {
            source = "export const COMPOSITION_DURATION_IN_FRAMES = \(BroadcastFrame.fps * 5);\n" + source
        }
        // Components that are written further down don't exist yet. Show what is inside them.
        var known = Set<String>()
        for match in source.matches(of: /<([A-Z]\w*)/) where known.insert(String(match.1)).inserted {
            let name = String(match.1)
            let declared = #"\b(const|let|var|function|class)\s+\#(name)\b|\bimport\b[^;'"]*\b\#(name)\b"#
            if source.range(of: declared, options: .regularExpression) == nil {
                source += "\nfunction \(name)(props: any) { return props.children ?? null; }"
            }
        }
        return source + "\n"
    }

    /// Every place where an element has just opened or ended, with what would close the file there.
    private static func cuts(in text: [UInt8]) -> [(end: Int, closing: String)] {
        var stack: [Frame] = []
        var cuts: [(end: Int, closing: String)] = []
        var i = 0
        /// The last code character that isn't space, to tell `<div` from `a < b`.
        var before = UInt8(ascii: ";")
        var word: [UInt8] = []

        func at(_ index: Int) -> UInt8 { index < text.count ? text[index] : 0 }
        func isName(_ byte: UInt8) -> Bool {
            (byte >= 97 && byte <= 122) || (byte >= 65 && byte <= 90) || (byte >= 48 && byte <= 57)
                || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$") || byte >= 128
        }
        func mark() { cuts.append((i, stack.reversed().map(\.closing).joined())) }
        /// False when the string isn't finished yet.
        func skipString(_ quote: UInt8, escapes: Bool) -> Bool {
            i += 1
            while i < text.count {
                if escapes && text[i] == UInt8(ascii: "\\") { i += 2; continue }
                if text[i] == quote { i += 1; return true }
                i += 1
            }
            return false
        }
        func openTag() {
            i += 1
            let start = i
            while isName(at(i)) || at(i) == UInt8(ascii: ".") || at(i) == UInt8(ascii: "-") { i += 1 }
            stack.append(.tag(String(decoding: text[start..<i], as: UTF8.self)))
        }
        func startsExpression() -> Bool {
            if word == Array("return".utf8) { return true }
            return word.isEmpty && "(,=?:&|{[;}>!".utf8.contains(before)
        }

        while i < text.count {
            let byte = text[i]
            switch stack.last {
            case .element:
                if byte == UInt8(ascii: "{") {
                    stack.append(.code(close: "}", ternaries: 0))
                    before = byte
                    word = []
                    i += 1
                } else if byte == UInt8(ascii: "<") {
                    guard i + 1 < text.count else { return cuts }
                    if at(i + 1) == UInt8(ascii: "/") {
                        guard let end = text[i...].firstIndex(of: UInt8(ascii: ">")) else { return cuts }
                        i = end + 1
                        stack.removeLast()
                        before = UInt8(ascii: ")")
                        mark()
                    } else { openTag() }
                } else {
                    i += 1
                    // Words appear while they are typed.
                    if i == text.count, byte < 128 { mark() }
                }
            case .tag(let name):
                if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                    guard skipString(byte, escapes: false) else { return cuts }
                } else if byte == UInt8(ascii: "{") {
                    stack.append(.code(close: "}", ternaries: 0))
                    before = byte
                    word = []
                    i += 1
                } else if byte == UInt8(ascii: "/"), at(i + 1) == UInt8(ascii: ">") {
                    i += 2
                    stack.removeLast()
                    before = UInt8(ascii: ")")
                    word = []
                    mark()
                } else if byte == UInt8(ascii: ">") {
                    i += 1
                    stack[stack.count - 1] = .element(name)
                    mark()
                } else { i += 1 }
            case .template:
                if byte == UInt8(ascii: "\\") { i += 2 }
                else if byte == UInt8(ascii: "`") {
                    stack.removeLast()
                    before = UInt8(ascii: ")")
                    i += 1
                } else if byte == UInt8(ascii: "$"), at(i + 1) == UInt8(ascii: "{") {
                    stack.append(.code(close: "}", ternaries: 0))
                    before = UInt8(ascii: "{")
                    word = []
                    i += 2
                } else { i += 1 }
            case .code, nil:
                if isName(byte) {
                    let start = i
                    while isName(at(i)) { i += 1 }
                    word = Array(text[start..<i])
                    before = byte
                    continue
                }
                switch byte {
                case UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "\r"), UInt8(ascii: "\t"):
                    i += 1
                    continue
                case UInt8(ascii: "/") where at(i + 1) == UInt8(ascii: "/"):
                    while i < text.count, text[i] != UInt8(ascii: "\n") { i += 1 }
                    continue
                case UInt8(ascii: "/") where at(i + 1) == UInt8(ascii: "*"):
                    i += 2
                    while i < text.count, !(text[i] == UInt8(ascii: "*") && at(i + 1) == UInt8(ascii: "/")) { i += 1 }
                    i += 2
                    continue
                case UInt8(ascii: "/") where startsExpression():
                    guard skipString(byte, escapes: true) else { return cuts }
                    before = UInt8(ascii: ")")
                case UInt8(ascii: "\""), UInt8(ascii: "'"):
                    guard skipString(byte, escapes: true) else { return cuts }
                    before = UInt8(ascii: ")")
                case UInt8(ascii: "`"):
                    stack.append(.template)
                    i += 1
                case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
                    let close = byte == UInt8(ascii: "(") ? ")" : byte == UInt8(ascii: "[") ? "]" : "}"
                    stack.append(.code(close: close, ternaries: 0))
                    before = byte
                    i += 1
                case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
                    guard case .code(let close, _)? = stack.last, close.utf8.first == byte else { return cuts }
                    stack.removeLast()
                    before = byte
                    i += 1
                case UInt8(ascii: "<") where startsExpression()
                    && (at(i + 1) == UInt8(ascii: ">") || (isName(at(i + 1)) && at(i + 1) > 57)):
                    openTag()
                default:
                    if case .code(let close, let ternaries)? = stack.last {
                        if byte == UInt8(ascii: "?") {
                            // Skip `a?.b` and `a ?? b`.
                            if at(i + 1) == byte || (at(i + 1) == UInt8(ascii: ".") && !(48...57).contains(at(i + 2))) { i += 1 }
                            else { stack[stack.count - 1] = .code(close: close, ternaries: ternaries + 1) }
                        } else if byte == UInt8(ascii: ":"), ternaries > 0 {
                            stack[stack.count - 1] = .code(close: close, ternaries: ternaries - 1)
                        }
                    }
                    // Only an arrow makes `>` the start of an expression.
                    before = byte == UInt8(ascii: ">") && at(i - 1) != UInt8(ascii: "=") ? UInt8(ascii: ")") : byte
                    i += 1
                }
                word = []
            }
        }
        return cuts
    }
}

/// A graphic while an agent is still writing it. Each new element is compiled and
/// joins the picture in Preview. It is not a layer of the show, so nothing can take
/// it to Program before the finished graphic has been checked and staged.
@MainActor @Observable
final class BroadcastSketch {
    let picture: BroadcastSketchPicture
    /// Something of the graphic is on screen.
    private(set) var isVisible = false
    private let size: CGSize
    private let live: LiveAppData?
    @ObservationIgnored private let folder = FileManager.default.temporaryDirectory
        .appending(path: "FlowcyCutSketch-\(UUID().uuidString)", directoryHint: .isDirectory)
    @ObservationIgnored private var answer = ""
    @ObservationIgnored private var drawn = 0
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var finished = false

    /// - Parameter graphic: The graphic that is being changed, which the sketch covers for.
    init(size: CGSize, replacing graphic: BroadcastSource? = nil, live: LiveAppData? = nil) {
        self.size = size
        self.live = live
        picture = BroadcastSketchPicture(replacing: graphic, live: live)
    }

    /// Takes the whole answer so far. Whatever arrives while a draft is drawn is part of the next one.
    func write(_ text: String) {
        guard !finished else { return }
        // A correction starts the file again.
        if text.utf8.count < answer.utf8.count { drawn = 0 }
        answer = text
        guard worker == nil else { return }
        worker = Task { [weak self] in
            var seen = -1
            while let self, !Task.isCancelled, seen != self.answer.utf8.count {
                let answer = self.answer
                seen = answer.utf8.count
                if let next = await Self.draw(answer, after: self.drawn, size: self.size, live: self.live, in: self.folder),
                   !Task.isCancelled, self.answer.utf8.count >= seen {
                    self.drawn = next.end
                    self.picture.show(next.stage)
                    self.isVisible = true
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            self?.worker = nil
        }
    }

    /// Stops drawing. The last picture stays until the desk removes the sketch.
    func finish() {
        finished = true
        worker?.cancel()
        try? FileManager.default.removeItem(at: folder)
    }

    /// Drafts go through the same checks as a finished file before they run.
    @concurrent private static func draw(_ answer: String, after: Int, size: CGSize, live: LiveAppData?,
                                         in folder: URL) async -> (end: Int, stage: BroadcastStage)? {
        for draft in BroadcastSketchSource.drafts(of: answer) where draft.end > after {
            guard !Task.isCancelled else { return nil }
            do {
                let composition = try await DirectorComposition.read(draft.source, size: size)
                try RemotionRuntime.scaffold(at: folder, includeComposition: false)
                try composition.source.write(to: folder.appending(path: "src/Composition.tsx"), atomically: true, encoding: .utf8)
                let motion = try await BroadcastMotion(folder: folder)
                let stage = BroadcastStage(motion, live: live)
                while !stage.isReady {
                    if stage.problem != nil { throw CocoaError(.featureUnsupported) }
                    try await Task.sleep(for: .milliseconds(10))
                }
                return (draft.end, stage)
            } catch { continue }
        }
        return nil
    }
}

/// Plays the newest draft over the preview, and keeps time while drafts replace each other.
nonisolated final class BroadcastSketchPicture: @unchecked Sendable {
    /// The composition the sketch stands in for.
    let replaces: String?
    private let placement: BroadcastSource
    private let live: LiveAppData?
    private let lock = NSLock()
    private var current: BroadcastStage?
    private var next: BroadcastStage?
    private var offered: Double?
    private var started: Double?

    var isVisible: Bool { lock.withLock { current != nil || next != nil } }

    init(replacing graphic: BroadcastSource?, live: LiveAppData?) {
        replaces = graphic?.locator
        self.live = live
        var placement = graphic ?? BroadcastSource(name: "", kind: .motion, locator: "")
        placement.frame = placement.endFrame ?? placement.frame
        placement.endFrame = nil
        placement.entry = .none
        placement.exit = .none
        self.placement = placement
    }

    func show(_ stage: BroadcastStage) {
        lock.withLock {
            next = stage
            offered = nil
        }
    }

    /// Monitor queue only.
    func image(at time: Double) -> CIImage? {
        let picture: CIImage? = lock.withLock {
            let start = started ?? time
            if let next {
                started = start
                offered = offered ?? time
                // The next draft catches up out of sight, so the picture never jumps back.
                _ = next.image(at: time - start, live: live, looping: true)
                if current == nil || next.isDrawn(at: time - start) || time - (offered ?? time) > 1 {
                    current = next
                    self.next = nil
                }
            }
            return current?.image(at: time - start, live: live, looping: true)
        }
        return picture.flatMap { BroadcastCompositor.layer($0, source: placement, elapsed: 1, movement: 0, exiting: nil) }
    }
}
