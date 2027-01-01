import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SwiftData
import UniformTypeIdentifiers

/// Creates the graphics of a show. Each one is a MotionSwift composition saved in the
/// project: the desk draws it live, and the operator or the agent can keep editing it.
enum BroadcastGraphics {
    typealias Progress = @MainActor (String) -> Void
    static let plate = CGSize(width: 960, height: 240)
    static let canvas = CGSize(width: BroadcastFrame.width, height: BroadcastFrame.height)

    static func prepare(_ text: String, animated: Bool, in document: ProjectDocument,
                        progress: @escaping Progress = { _ in }) async throws -> BroadcastSource {
        let title = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        progress(String(localized: "Preparing graphic…"))
        var graphic = try await store(title, source: BroadcastTemplates.title(title, animated: animated),
                                      frames: BroadcastFrame.fps * 3, size: plate, in: document)
        graphic.entry = animated ? .none : .slide
        return graphic
    }

    /// The results and the QR code of an audience app, ready to show together.
    static func audience(_ app: LiveApp, in document: ProjectDocument) async throws -> (results: BroadcastSource, code: BroadcastSource) {
        let results = try await store(String((String(localized: "Results") + " · " + app.title).prefix(80)),
                                      source: BroadcastTemplates.results(app), frames: BroadcastFrame.fps * 2,
                                      size: canvas, app: app, in: document)
        do {
            let code = try await store(String((String(localized: "QR code") + " · " + app.title).prefix(80)),
                                       source: BroadcastTemplates.code(app), frames: BroadcastFrame.fps,
                                       size: canvas, in: document)
            return (results, code)
        } catch {
            discard(results, in: document)
            throw error
        }
    }

    // MARK: - Files

    static func folder(of source: BroadcastSource, in document: ProjectDocument) -> URL {
        document.storage.packageURL.appending(path: source.locator, directoryHint: .isDirectory)
    }

    static func project(of source: BroadcastSource, in document: ProjectDocument) -> RemotionProject? {
        guard source.kind == .motion, let id = UUID(uuidString: (source.locator as NSString).lastPathComponent) else { return nil }
        return try? document.container.mainContext
            .fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first
    }

    /// Mirrors an edited composition into the document and returns its new revision.
    static func sync(_ source: BroadcastSource, in document: ProjectDocument) throws -> String {
        let folder = folder(of: source, in: document)
        if let project = project(of: source, in: document) {
            let text = try String(contentsOf: folder.appending(path: "src/Composition.tsx"), encoding: .utf8)
            if project.compositionSource != text {
                project.compositionSource = text
                project.updatedAt = Date()
                try document.container.mainContext.save()
            }
        }
        return try BroadcastSource.revision(of: folder)
    }

    static func discard(_ source: BroadcastSource, in document: ProjectDocument) {
        guard let project = project(of: source, in: document) else { return }
        remove(project, in: document)
    }

    private static func remove(_ project: RemotionProject, in document: ProjectDocument) {
        let context = document.container.mainContext
        try? FileManager.default.removeItem(at: document.storage.remotionProjectDir(id: project.id))
        context.delete(project)
        try? context.save()
    }

    /// Saves a composition as an ordinary project of the film and draws it once, so
    /// nothing reaches Staged Graphics that can't be shown.
    private static func store(_ name: String, source: String, frames: Int, size: CGSize, brief: String = "",
                              app: LiveApp? = nil, in document: ProjectDocument) async throws -> BroadcastSource {
        let isCanvas = size == canvas
        let context = document.container.mainContext
        let project = RemotionProject(name: name)
        project.transparentBackground = true
        project.prompt = brief
        project.compositionWidth = Int(size.width)
        project.compositionHeight = Int(size.height)
        project.compositionFps = BroadcastFrame.fps
        project.durationSeconds = Double(frames) / Double(BroadcastFrame.fps)
        project.compositionSource = source
        context.insert(project)
        do {
            let folder = document.storage.remotionProjectDir(id: project.id)
            try RemotionRuntime.scaffold(at: folder, includeComposition: false)
            try source.write(to: folder.appending(path: "src/Composition.tsx"), atomically: true, encoding: .utf8)
            try await check(folder, app: app)
            try Task.checkCancellation()
            try context.save()
            return BroadcastSource(name: name, kind: .motion, locator: "Remotion/\(project.id.uuidString)",
                                   frame: isCanvas ? BroadcastSource.full : BroadcastSource.lowerThird,
                                   exit: .fade, usesCanvasPlacement: isCanvas,
                                   revision: try BroadcastSource.revision(of: folder), liveApp: app?.code)
        } catch {
            remove(project, in: document)
            throw error
        }
    }

    /// Compiles the composition and draws frames across its whole length: before any
    /// answers arrive, and again with a full set of results.
    private static func check(_ folder: URL, app: LiveApp?) async throws {
        do {
            let motion = try await BroadcastMotion(folder: folder)
            try await motion.check(live: app?.empty)
            if let app { try await motion.check(live: app.sample) }
        } catch {
            try Task.checkCancellation()
            throw DirectorComposition.Invalid(message: diagnostic(error, in: folder))
        }
    }

    /// One line without local paths. It may be sent to the agent to fix.
    private static func diagnostic(_ error: Error, in folder: URL) -> String {
        var text = String(describing: error)
        for path in [folder.path, folder.resolvingSymlinksInPath().path, NSHomeDirectory()] {
            text = text.replacingOccurrences(of: path, with: "")
        }
        text = text.replacingOccurrences(of: #"(file://)?(/[\w.@~%+-]+){3,}/?"#, with: "", options: .regularExpression)
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? String(localized: "The graphic couldn’t be drawn.") : String(line.prefix(350))
    }

    // MARK: - Agent

    #if os(macOS)
    /// - Parameter app: An audience app the design may follow.
    static func generate(_ name: String, style: BroadcastGraphicStyle, agent: DirectorAgent?, app: LiveApp? = nil, sketch: BroadcastSketch? = nil,
                         in document: ProjectDocument, progress: @escaping Progress = { _ in }) async throws -> BroadcastSource {
        let brief: String
        switch style {
        case .title:
            return try await prepare(name, animated: false, in: document, progress: progress)
        case .animatedTitle:
            // With an on-device director, a name should appear at once and cost nothing.
            guard let agent, agent.canDraw, !agent.listensOnDevice else {
                return try await prepare(name, animated: true, in: document, progress: progress)
            }
            brief = "Design an animated speaker introduction in the lower third. Exact name: \(name)"
        case .remotion(let request):
            brief = request
        }
        return try await design("Visual brief:\n" + brief, size: canvas, app: app, agent: agent, sketch: sketch, progress: progress) { design in
            try await store(name, source: design.source, frames: design.frames, size: canvas, brief: brief,
                            app: design.followsData ? app : nil, in: document)
        }
    }

    /// Changes a staged graphic in place. The previous file returns if the result can't be drawn.
    static func redraw(_ graphic: BroadcastSource, change: String, agent: DirectorAgent?, app: LiveApp?, sketch: BroadcastSketch? = nil,
                       in document: ProjectDocument, progress: @escaping Progress = { _ in }) async throws -> BroadcastSource {
        let folder = folder(of: graphic, in: document)
        let file = folder.appending(path: "src/Composition.tsx")
        let previous = try String(contentsOf: file, encoding: .utf8)
        guard previous.utf8.count <= 48_000 else {
            throw DirectorAgent.Failure(message: String(localized: "This graphic is too large for the agent. Use Edit Design instead."))
        }
        let project = project(of: graphic, in: document)
        let size = project.map { CGSize(width: $0.compositionWidth, height: $0.compositionHeight) } ?? canvas
        let prompt = """
            Change this graphic and return the entire file. Keep everything that wasn't mentioned.
            Requested change:
            \(change)

            Current file:
            \(previous)
            """
        return try await design(prompt, size: size, app: app, agent: agent, sketch: sketch, progress: progress) { design in
            // The editor may have saved while the agent was writing.
            guard try String(contentsOf: file, encoding: .utf8) == previous else {
                throw DirectorAgent.Failure(message: String(localized: "The graphic was edited in the meantime. Ask again."))
            }
            let follows = design.followsData ? app : nil
            do {
                try design.source.write(to: file, atomically: true, encoding: .utf8)
                try await check(folder, app: follows)
                try Task.checkCancellation()
                var changed = graphic
                changed.revision = try sync(graphic, in: document)
                changed.liveApp = follows?.code
                project?.durationSeconds = Double(design.frames) / Double(BroadcastFrame.fps)
                return changed
            } catch {
                try? previous.write(to: file, atomically: true, encoding: .utf8)
                throw error
            }
        }
    }

    /// Asks for a file and lets the agent correct it once. Provider, cancellation,
    /// storage and session failures must not start another generation.
    private static func design(_ request: String, size: CGSize, app: LiveApp?, agent: DirectorAgent?, sketch: BroadcastSketch?,
                               progress: @escaping Progress,
                               accept: (DirectorComposition) async throws -> BroadcastSource) async throws -> BroadcastSource {
        guard let agent, agent.canDraw else {
            throw DirectorAgent.Failure(message: String(localized: "Choose an agent in Director Settings to draw graphics."))
        }
        var prompt = request
        let configuration = agent.configurationID
        var retry = false
        while true {
            guard configuration == agent.configurationID else { throw CancellationError() }
            let answer = try await agent.write(instructions: DirectorComposition.instructions(size: size, app: app), prompt: prompt,
                                               phase: retry ? String(localized: "Correcting graphic") : String(localized: "Writing graphic"),
                                               onText: { sketch?.write($0) }, progress: progress)
            do {
                progress(String(localized: "Checking graphic…"))
                let design = try await DirectorComposition.read(answer, size: size)
                try Task.checkCancellation()
                return try await accept(design)
            } catch let invalid as DirectorComposition.Invalid {
                try Task.checkCancellation()
                guard !retry else { throw invalid }
                retry = true
                prompt += "\nMotionSwift rejected the previous file. \(invalid.message)\nFix it and return the entire file.\n\(answer.prefix(16000))"
            }
        }
    }
    #endif

    // A still picture for the UI test fixture, which must not depend on the renderer.
    nonisolated static func namePlate(_ title: String) throws -> Data {
        let data = NSMutableData()
        guard let context = CGContext(data: nil, width: 960, height: 240, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.setFillColor(red: 0.035, green: 0.06, blue: 0.13, alpha: 0.93)
        context.addPath(CGPath(roundedRect: CGRect(x: 10, y: 20, width: 940, height: 200),
                               cornerWidth: 28, cornerHeight: 28, transform: nil))
        context.fillPath()
        context.setFillColor(red: 0.24, green: 0.88, blue: 0.83, alpha: 1)
        context.fill(CGRect(x: 48, y: 69, width: 10, height: 102))
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 84, nil)
        let string = NSAttributedString(string: title, attributes: [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(string)
        let scale = min(1, 820 / max(1, CTLineGetTypographicBounds(line, nil, nil, nil)))
        context.translateBy(x: 94, y: 120 - 30 * scale)
        context.scaleBy(x: scale, y: scale)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}
