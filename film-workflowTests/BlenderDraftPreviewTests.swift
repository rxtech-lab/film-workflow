import AppKit
import Metal
import SceneKit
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

    @Test("Blender's full orthographic span fills the fitted axis and perspective can be restored")
    func cameraProjection() throws {
        var design = BlenderDesign(scene: scene, nodes: [.init(name: "Camera", kind: .camera, orthoScale: 16)])
        let graph = BlenderSceneGraph()
        graph.apply(design, frame: scene.first, cameraView: true)
        let camera = try #require(graph.previewCamera(for: design).camera)
        #expect(camera.usesOrthographicProjection)
        #expect(camera.projectionDirection == .horizontal)
        // The edge of a 16-unit view is eight units from the center in camera space.
        #expect(abs(camera.projectionTransform.m11 * 8 - 1) < 0.0001)
        design.scene.width = 240
        graph.apply(design, frame: scene.first, cameraView: true)
        #expect(camera.projectionDirection == .vertical)
        #expect(abs(camera.projectionTransform.m22 * 8 - 1) < 0.0001)
        design.nodes[0].orthoScale = nil
        graph.apply(design, frame: scene.first, cameraView: true)
        #expect(!camera.usesOrthographicProjection)
    }

    @Test("A sign reuses its imported glyphs until the displayed text changes")
    func signPreview() throws {
        let triangle: [Float] = [-1, -0.5, 0, 0, 0, 1, 1, -0.5, 0, 0, 0, 1, 0, 0.5, 0, 0, 0, 1]
        let sign = BlenderNode(name: "Sign", kind: .text, dimensions: .init(x: 2, y: 1, z: 0.05),
                               center: .init(x: 1), preview: triangle.withUnsafeBytes { Data($0) },
                               previewText: "Pitstop", text: "Pitstop")
        var design = BlenderDesign(scene: scene, nodes: [sign])
        let graph = BlenderSceneGraph()
        func visual() throws -> SCNNode {
            graph.apply(design, frame: scene.first, cameraView: true)
            return try #require(graph.nodes[sign.id]?.childNodes.first)
        }
        try design.validate()
        let imported = try visual()
        #expect(imported.geometry?.sources(for: .vertex).first?.vectorCount == 3)
        #expect(imported.position.x == 1)
        #expect(try visual() === imported)

        design.nodes[0].text = "Service Station"
        try design.validate()
        let edited = try visual()
        let text = try #require(edited.geometry as? SCNText)
        #expect(text.string as? String == "Service Station")
        #expect(edited.position.x == 1)
        let (low, high) = text.boundingBox
        #expect(abs((high.x - low.x) * edited.scale.x - 2) < 0.0001)
        #expect((high.y - low.y) * edited.scale.y <= 1.0001)

        design.nodes[0].text = sign.text
        #expect(try visual().geometry?.sources(for: .vertex).first?.vectorCount == 3)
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
