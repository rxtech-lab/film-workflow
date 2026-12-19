import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SwiftData
import UniformTypeIdentifiers

enum BroadcastGraphics {
    static func prepare(_ text: String, animated: Bool, in document: ProjectDocument,
                        progress: @escaping @MainActor (RenderProgress) -> Void = { _ in }) async throws -> BroadcastSource {
        let title = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let path: String
        if animated {
            let context = document.container.mainContext
            let project = RemotionProject(name: title)
            project.transparentBackground = true
            project.compositionWidth = 960
            project.compositionHeight = 240
            project.compositionFps = BroadcastFrame.fps
            project.durationSeconds = 1
            project.compositionSource = try composition(title: title)
            context.insert(project)
            do {
                try RemotionCodeBuilder.writeComposition(project: project, source: project.compositionSource)
                let movie = try await RemotionRenderService.ensureRender(project: project, width: 960, height: 240,
                                                                        fps: project.compositionFps, context: context,
                                                                        preserveAlpha: true, onProgress: progress)
                try Task.checkCancellation()
                path = movie.filePath
            } catch {
                RemotionProjectService.delete(project, context: context)
                try? context.save()
                throw error
            }
        } else {
            let png = try await Task.detached(priority: .userInitiated) { try namePlate(title) }.value
            try Task.checkCancellation()
            path = try document.storage.saveImage(png, fileExtension: "png")
        }
        return BroadcastSource(name: title, kind: animated ? .animation : .image, locator: path,
                               frame: BroadcastSource.lowerThird, entry: animated ? .none : .slide, exit: .fade)
    }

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
