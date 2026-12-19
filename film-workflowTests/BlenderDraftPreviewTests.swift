import AppKit
import Metal
import SwiftData
import Testing
import VideoEditorCore
@testable import film_workflow

@MainActor
@Suite("3D library draft frames")
struct BlenderDraftPreviewTests {
    private let scene = BlenderScene(name: "Scene", first: 11, last: 250, step: 2,
                                     fpsNumerator: 24, fpsDenominator: 1, width: 640, height: 360)

    @Test("The draft clock samples stepped frames and clamps to the last included frame")
    func frameMapping() {
        #expect(scene.previewFrame(at: -1) == 11)
        #expect(scene.previewFrame(at: 1 / 24) == 11)
        #expect(scene.previewFrame(at: 2 / 24) == 13)
        #expect(scene.previewFrame(at: 5) == 131)
        #expect(scene.previewFrame(at: scene.duration) == 249)
        #expect(scene.previewFrame(at: .nan) == 11)
    }

    @Test("The filmstrip and viewer get different poses before the first movie exists",
          .enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func animatedDraft() async throws {
        let root = (ProcessInfo.processInfo.environment["RXFILM_BLENDER_TEST_ROOT"].map { URL(filePath: $0) }
                    ?? FileManager.default.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = try ProjectDocument.create(at: root.appending(path: "Draft.rxfilmstudio"))
        let asset = ImportedAsset(name: "Moving cube", kind: .video, originalPath: "")
        var design = BlenderDesign.starter(scene: scene)
        design.nodes[0].keyframes = [
            .init(frame: scene.first, pose: .init()),
            .init(frame: 131, pose: .init(location: .init(x: 8))),
        ]
        // Only the validated sidecar is needed. No Blender installation or movie.
        let output = root.appending(path: "Source.blend")
        try Data([1]).write(to: output)
        try BlenderAuthoring.publish(output, design: design, to: asset, context: document.container.mainContext)
        let source = asset.makeLibPreviewSource()
        #expect(source.isTemporal && source.canScrub)
        #expect(source.duration == scene.duration)
        let size = CGSize(width: 320, height: 180)
        let first = try #require(await source.thumbnail(at: 0, maximumSize: size))
        let moved = try #require(await source.thumbnail(at: 5, maximumSize: size))
        func center(_ image: CGImage) throws -> NSColor {
            let pixels = NSBitmapImageRep(cgImage: image)
            return try #require(pixels.colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB))
        }
        let cube = try center(first)
        let background = try center(moved)
        #expect(cube.blueComponent > background.blueComponent + 0.1)
        #expect(asset.blenderPreviewURL == nil)
        await document.close()
    }
}
