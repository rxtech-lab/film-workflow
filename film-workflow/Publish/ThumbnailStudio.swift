import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
import VideoEditorCore

/// Sizing and encoding for thumbnails.
nonisolated enum ThumbnailImage {
    /// Fills a `width` × `height` canvas. A picture of a clearly different
    /// shape, such as a frame of a vertical video, is shown whole over a
    /// blurred copy of itself instead of losing most of its height.
    static func fitted(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        let picture = CIImage(cgImage: image)
        let fill = max(canvas.width / picture.extent.width, canvas.height / picture.extent.height)
        let fit = min(canvas.width / picture.extent.width, canvas.height / picture.extent.height)
        func placed(_ scale: CGFloat) -> CIImage {
            let scaled = picture.samplingLinear().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            return scaled.transformed(by: CGAffineTransform(translationX: canvas.midX - scaled.extent.midX, y: canvas.midY - scaled.extent.midY))
        }
        var result = placed(fill)
        if fill > fit * 1.4 {
            result = placed(fit).composited(over: result.clampedToExtent().applyingGaussianBlur(sigma: 40)
                .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.12]))
        }
        return CIContext().createCGImage(result.cropped(to: canvas), from: canvas)
    }

    enum Failure: LocalizedError {
        case tooLarge
        var errorDescription: String? { String(localized: "The thumbnail could not be saved small enough. Try another image.") }
    }

    /// The best-looking JPEG that stays within `maxBytes`.
    static func jpeg(_ image: CGImage, maxBytes: Int) throws -> Data {
        for quality in [0.92, 0.85, 0.75, 0.6, 0.45, 0.3] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { break }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { break }
            if data.length <= maxBytes { return data as Data }
        }
        throw Failure.tooLarge
    }
}

/// One thumbnail in the making: a picture from the video or an image model, and
/// optionally a designed layer over it.
///
/// The layer is a Remotion composition that a model writes and MotionSwift
/// renders, so it is real text in real fonts that can be changed by asking,
/// rather than lettering baked in by an image model.
@MainActor
@Observable
final class ThumbnailStudio {
    enum Base: Equatable {
        case frame(TimeInterval)
        case generated(String)
    }

    private struct Version {
        var base: Base
        var picture: CGImage
        var design: String?
        var result: CGImage
    }

    let source: LibPreviewSource?
    let duration: TimeInterval
    let spec: PublishFieldSchema.ImageSpec

    private var versions: [Version] = []
    /// What is being worked on, for the status overlay.
    private(set) var status: String?
    var error: String?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var runID = 0

    init(source: LibPreviewSource?, duration: TimeInterval, spec: PublishFieldSchema.ImageSpec) {
        self.source = source
        self.duration = duration
        self.spec = spec
    }

    var image: CGImage? { versions.last?.result }
    var base: Base? { versions.last?.base }
    var hasDesign: Bool { versions.last?.design != nil }
    var isWorking: Bool { status != nil }
    var canUndo: Bool { versions.count > 1 && !isWorking }

    func undo() { if canUndo { versions.removeLast() } }
    func clear() { cancel(); versions = [] }

    func jpeg() throws -> Data? { try image.map { try ThumbnailImage.jpeg($0, maxBytes: spec.maxBytes) } }

    // MARK: - Actions

    /// Everything goes through here: one thing at a time, one status, one error.
    private func run(_ message: String, _ operation: @escaping @MainActor () async throws -> Void) {
        cancel()
        error = nil
        status = message
        let id = runID
        work = Task {
            do { try await operation() }
            catch is CancellationError {}
            catch { if runID == id { self.error = error.localizedDescription } }
            if runID == id { status = nil }
        }
    }

    /// Stops at once for the person, even when a model takes a while to notice.
    func cancel() {
        work?.cancel()
        runID += 1
        status = nil
    }

    /// Waits for the current action, for callers that chain several.
    func finish() async { await work?.value }

    func useFrame(at time: TimeInterval) {
        run(String(localized: "Getting the frame…")) { [self] in try await setFrame(time) }
    }

    func useBestFrame(_ choice: AIChoice, context: PublishContext) {
        run(String(localized: "Choosing a frame…")) { [self] in try await setFrame(try await bestFrame(choice, context: context)) }
    }

    func generate(_ choice: AIChoice, prompt: String, usingCurrentImage: Bool) {
        run(String(localized: "Generating an image…")) { [self] in
            var reference: URL?
            if usingCurrentImage, let picture = versions.last?.picture {
                let url = FileStorage.temporaryFileURL(extension: "jpg")
                try ThumbnailImage.jpeg(picture, maxBytes: 2_000_000).write(to: url)
                reference = url
            }
            defer { if let reference { try? FileManager.default.removeItem(at: reference) } }
            let full = prompt + "\n\nWide 16:9 composition for a video thumbnail. No text, letters, logos or watermarks in the image."
            try await setBase(.generated(prompt), picture: try await PublishAI.image(choice, prompt: full, reference: reference))
        }
    }

    func design(_ choice: AIChoice, instruction: String, context: PublishContext) {
        run(String(localized: "Designing the thumbnail…")) { [self] in
            guard let current = versions.last else { return }
            let (code, result) = try await ThumbnailDesigner.design(over: current.picture, spec: spec, previous: current.design,
                                                                    instruction: instruction, context: context, choice: choice)
            try Task.checkCancellation()
            push(Version(base: current.base, picture: current.picture, design: code, result: result))
        }
    }

    func removeDesign() {
        guard let current = versions.last, current.design != nil else { return }
        push(Version(base: current.base, picture: current.picture, design: nil, result: current.picture))
    }

    private func push(_ version: Version) {
        versions.append(version)
        if versions.count > 20 { versions.removeFirst() }
    }

    private func setFrame(_ time: TimeInterval) async throws {
        guard let source, let frame = await source.thumbnail(at: time, maximumSize: CGSize(width: spec.width, height: spec.width)) else {
            throw BlenderFailure(String(localized: "That frame could not be read. Choose another moment."))
        }
        try await setBase(.frame(time), picture: frame)
    }

    private func setBase(_ base: Base, picture: CGImage) async throws {
        guard let fitted = ThumbnailImage.fitted(picture, width: spec.width, height: spec.height) else { throw PublishAI.Failure.noImage(nil) }
        // A new picture under an existing design keeps the design.
        if let design = versions.last?.design, let result = try? await ThumbnailDesigner.render(design, over: fitted, spec: spec) {
            try Task.checkCancellation()
            push(Version(base: base, picture: fitted, design: design, result: result))
        } else {
            try Task.checkCancellation()
            push(Version(base: base, picture: fitted, design: nil, result: fitted))
        }
    }

    /// The model looks at evenly spread frames and names one.
    private func bestFrame(_ choice: AIChoice, context: PublishContext) async throws -> TimeInterval {
        guard let source else { throw PublishAI.Failure.noImage(nil) }
        let stills = await SequenceStills.sample(source, duration: duration, count: 12, size: CGSize(width: 640, height: 640))
        guard !stills.isEmpty else { throw PublishAI.Failure.noImage(nil) }
        let folder = FileStorage.temporaryFileURL(extension: "")
        defer { try? FileManager.default.removeItem(at: folder) }
        let images = PublishAI.seesImages(choice) ? try SequenceStills.write(stills, to: folder) : []
        let list = stills.enumerated().map { "\($0.offset + 1): \(ReportContent.Suggestion.clock($0.element.time))" }.joined(separator: "\n")
        let answer = try await PublishAI.object(choice, instructions: """
            Choose the frame that would make the best thumbnail for this video: a clear subject, a readable expression or \
            action, good light, no motion blur, no half-finished transition, and honest about what the video shows.
            """, prompt: "Frames, numbered in order, with their times:\n\(list)\n\n\(context.brief)", shape: #"{"frame": 1}"#, images: images)
        let number = (answer["frame"] as? NSNumber)?.intValue ?? Int(answer["frame"] as? String ?? "") ?? 1
        return stills[min(max(1, number), stills.count) - 1].time
    }
}

/// Writes and renders the designed layer.
enum ThumbnailDesigner {
    static func instructions(_ spec: PublishFieldSchema.ImageSpec) -> String {
        """
        You design YouTube thumbnails as a single still Remotion composition in TSX, drawn over a background picture.

        \(RemotionMCPHandlers.authoringInstructions)

        Rules for this file:
        - Export exactly COMPOSITION_FPS = 30, COMPOSITION_DURATION_IN_FRAMES = 1, COMPOSITION_WIDTH = \(spec.width), \
        COMPOSITION_HEIGHT = \(spec.height) and `export const MyComposition: React.FC`. Import only from "remotion".
        - The background is staticFile("background.jpg"), already \(spec.width)x\(spec.height). Draw it first, full size.
        - One still frame: no animation.
        - It is seen at 320 pixels wide. Use at most five words, at least 90 pixels tall, heavy weight, with strong \
        contrast against what is behind them. Fonts: Helvetica Neue, Arial Black, Impact, Avenir Next or PingFang SC.
        - Keep text off faces and out of the bottom right corner, where the duration is shown.
        - Say something the video delivers. Don't repeat the title word for word.
        Reply with the complete file in one ```tsx block and nothing else.
        """
    }

    static func design(over picture: CGImage, spec: PublishFieldSchema.ImageSpec, previous: String?, instruction: String,
                       context: PublishContext, choice: AIChoice) async throws -> (code: String, image: CGImage) {
        let reference = FileStorage.temporaryFileURL(extension: "jpg")
        defer { try? FileManager.default.removeItem(at: reference) }
        try ThumbnailImage.jpeg(picture, maxBytes: 600_000).write(to: reference)
        let images = PublishAI.seesImages(choice) ? [reference] : []
        let wish = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        var prompt = context.brief + "\n\nThe attached picture is the background."
        if let previous { prompt += "\n\nThis is the current design. Change only what is asked for:\n```tsx\n\(previous)\n```" }
        prompt += "\n\nRequest: " + (wish.isEmpty ? "Design the strongest thumbnail for this video." : wish)

        var problem: String?
        for _ in 0..<3 {
            let ask = problem.map { prompt + "\n\nThe last version did not render: \($0)\nFix it and send the complete file." } ?? prompt
            let code = Self.code(in: try await PublishAI.complete(choice, instructions: instructions(spec), prompt: ask, images: images))
            do { return (code, try await render(code, over: picture, spec: spec)) }
            catch is CancellationError { throw CancellationError() }
            catch { problem = String(error.localizedDescription.prefix(800)) }
        }
        throw BlenderFailure(String(localized: "The design could not be drawn. Try again or pick another model."))
    }

    static func code(in reply: String) -> String {
        guard let open = reply.range(of: "```") else { return reply }
        let body = reply[open.upperBound...].drop { $0 != "\n" }.dropFirst()
        return String(body[..<(body.range(of: "```")?.lowerBound ?? body.endIndex)])
    }

    static func render(_ code: String, over picture: CGImage, spec: PublishFieldSchema.ImageSpec) async throws -> CGImage {
        let folder = FileStorage.temporaryFileURL(extension: "")
        defer { try? FileManager.default.removeItem(at: folder) }
        try RemotionRuntime.scaffold(at: folder, includeComposition: false)
        try code.write(to: folder.appendingPathComponent("src/Composition.tsx"), atomically: true, encoding: .utf8)
        try ThumbnailImage.jpeg(picture, maxBytes: 4_000_000).write(to: folder.appendingPathComponent("public/background.jpg"))
        let output = folder.appendingPathComponent("thumbnail.png")
        try await MotionSwiftEngine.renderStill(projectDir: folder, frame: 0, width: spec.width, height: spec.height, to: output)
        guard let source = CGImageSourceCreateWithURL(output as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw PublishAI.Failure.noImage(nil)
        }
        return image
    }
}
