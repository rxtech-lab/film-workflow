#if os(macOS)
import FilmCoreProtocol
#endif
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SwiftData
import UniformTypeIdentifiers

enum BroadcastGraphics {
    #if os(iOS)
    static func prepare(_ text: String, animated: Bool, in document: ProjectDocument) async throws -> BroadcastSource {
        let title = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let png = try await Task.detached(priority: .userInitiated) { try namePlate(title) }.value
        try Task.checkCancellation()
        let path = try document.storage.saveImage(png, fileExtension: "png")
        return BroadcastSource(name: title, kind: .image, locator: path, frame: BroadcastSource.lowerThird,
                               entry: animated ? .slide : .fade, exit: .fade)
    }
    #else
    static func generate(_ name: String, style: BroadcastGraphicStyle, agent: DirectorAgent?, in document: ProjectDocument,
                         progress: @escaping @MainActor (RenderProgress) -> Void = { _ in }) async throws -> BroadcastSource {
        let brief: String
        switch style {
        case .title:
            return try await prepare(name, animated: false, in: document, progress: progress)
        case .animatedTitle:
            guard agent?.isEnabled == true else {
                return try await prepare(name, animated: true, in: document, progress: progress)
            }
            brief = "Design an animated speaker introduction in the lower third. Exact name: \(name)"
        case .remotion(let request):
            brief = request
        }
        guard let agent, agent.isEnabled else {
            throw DirectorAgent.Failure(message: String(localized: "Choose an agent in Director Settings to draw a Remotion graphic."))
        }

        // Retry an invalid composition once. Provider, cancellation, storage
        // and session failures must not start another generation.
        var prompt = "Visual brief:\n" + brief
        let configuration = agent.configurationID
        var retry = false
        while true {
            guard configuration == agent.configurationID else { throw CancellationError() }
            let phase = retry ? String(localized: "Correcting graphic") : String(localized: "Writing graphic")
            progress(.init(stage: .starting, detail: phase))
            var reported = 0
            let answer = try await agent.complete(instructions: DirectorComposition.instructions, prompt: prompt,
                                                  timeout: .seconds(120), maximumDuration: .seconds(480)) { bytes in
                // Avoid redrawing the desk for every token.
                guard reported == 0 || bytes - reported >= 256 else { return }
                reported = bytes
                let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                progress(.init(stage: .starting, detail: "\(phase) · \(size)"))
            }
            do {
                progress(.init(stage: .starting, detail: String(localized: "Checking graphic…")))
                let design = try await DirectorComposition.read(answer)
                try Task.checkCancellation()
                return try await render(name, source: design.source, frames: design.frames, brief: brief,
                                        in: document, progress: progress)
            } catch {
                try Task.checkCancellation()
                guard !retry else { throw error }
                let problem: String
                if let invalid = error as? DirectorComposition.Invalid {
                    problem = invalid.message
                } else if let rpc = error as? RPCError, rpc.code == -32603,
                          let diagnostic = rpc.message.range(of: #"error TS\d+|ms/[\w-]+|JavaScript: (?:\w*Error):"#, options: .regularExpression) {
                    // Do not send local project paths or the full compiler log to a provider.
                    let line = rpc.message[diagnostic.lowerBound...].prefix(while: { !$0.isNewline }).prefix(350)
                    problem = line.contains("/") ? String(rpc.message[diagnostic]) : String(line)
                } else { throw error }
                retry = true
                prompt += "\nMotionSwift rejected the previous file. \(problem)\nFix it and return the entire file.\n\(answer.prefix(16000))"
            }
        }
    }

    static func prepare(_ text: String, animated: Bool, in document: ProjectDocument,
                        progress: @escaping @MainActor (RenderProgress) -> Void = { _ in }) async throws -> BroadcastSource {
        let title = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        if animated {
            return try await render(title, source: composition(title: title), frames: BroadcastFrame.fps, brief: nil,
                                    in: document, progress: progress)
        }
        let png = try await Task.detached(priority: .userInitiated) { try namePlate(title) }.value
        try Task.checkCancellation()
        let path = try document.storage.saveImage(png, fileExtension: "png")
        return BroadcastSource(name: title, kind: .image, locator: path, frame: BroadcastSource.lowerThird,
                               entry: .slide, exit: .fade)
    }

    private static func render(_ name: String, source: String, frames: Int, brief: String?, in document: ProjectDocument,
                               progress: @escaping @MainActor (RenderProgress) -> Void) async throws -> BroadcastSource {
        let canvas = brief != nil
        let context = document.container.mainContext
        let project = RemotionProject(name: name)
        project.transparentBackground = true
        project.prompt = brief ?? ""
        project.compositionWidth = canvas ? BroadcastFrame.width : 960
        project.compositionHeight = canvas ? BroadcastFrame.height : 240
        project.compositionFps = BroadcastFrame.fps
        project.durationSeconds = Double(frames) / Double(project.compositionFps)
        project.compositionSource = source
        context.insert(project)
        do {
            try RemotionCodeBuilder.writeComposition(project: project, source: source)
            let movie = try await RemotionRenderService.ensureRender(
                project: project, width: project.compositionWidth, height: project.compositionHeight,
                fps: project.compositionFps, context: context, preserveAlpha: true, onProgress: progress
            )
            try Task.checkCancellation()
            return BroadcastSource(name: name, kind: .animation, locator: movie.filePath,
                                   frame: canvas ? BroadcastSource.full : BroadcastSource.lowerThird,
                                   exit: .fade, usesCanvasPlacement: canvas)
        } catch {
            RemotionProjectService.delete(project, context: context)
            try? context.save()
            throw error
        }
    }
    #endif

    // Local, deterministic alpha output. The spoken name never goes to an image provider.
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

    private static func composition(title: String) throws -> String {
        // Encode the title as a JS string literal, never as JSX markup.
        let value = String(decoding: try JSONEncoder().encode(title), as: UTF8.self)
        let font = min(84, max(10, 820 / max(1, title.count)))
        return """
        import React from 'react';
        import { AbsoluteFill, useCurrentFrame, interpolate } from 'remotion';
        export const COMPOSITION_FPS = 30;
        export const COMPOSITION_DURATION_IN_FRAMES = 30;
        export const COMPOSITION_WIDTH = 960;
        export const COMPOSITION_HEIGHT = 240;
        export const MyComposition = () => {
          const frame = useCurrentFrame();
          const x = interpolate(frame, [0, 14, 21], [-960, 22, 10], { extrapolateRight: 'clamp' });
          const reveal = interpolate(frame, [9, 23], [0, 1], { extrapolateLeft: 'clamp', extrapolateRight: 'clamp' });
          return <AbsoluteFill>
            <div style={{position:'absolute', left:x, top:20, width:940, height:200, borderRadius:28,
                         backgroundColor:'rgba(9,15,33,0.93)'}}>
              <div style={{position:'absolute', left:38, top:49, width:10, height:102, backgroundColor:'#3de0d4'}} />
              <div style={{position:'absolute', left:84, top:0, lineHeight:'200px', fontSize:\(font),
                           fontWeight:700, color:'white', fontFamily:'Helvetica Neue', opacity:reveal}}>{\(value)}</div>
            </div>
          </AbsoluteFill>;
        };
        """
    }
}
