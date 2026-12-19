import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import film_workflow

@Suite("Blender render service", .serialized)
struct BlenderRenderServiceTests {
    private let scene = BlenderScene(name: "Orbit", first: 49, last: 54, step: 2,
                                     fpsNumerator: 24000, fpsDenominator: 1001, width: 160, height: 90)

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("BlenderTests-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func image(at url: URL, alpha: Bool) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: scene.width, height: scene.height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.05, green: 0.52, blue: 0.83, alpha: alpha ? 0.4 : 1)
        context.fill(CGRect(x: 0, y: 0, width: scene.width, height: scene.height))
        context.setFillColor(red: 0.84, green: 0.45, blue: 0.25, alpha: 1)
        context.fill(CGRect(x: 8, y: 12, width: 56, height: 42))
        let png = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(png, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(png))
    }

    @Test("Frame-step timestamps use integer boundaries, including a partial final step")
    func exactTiming() throws {
        let encoder = BlenderMovieEncoder(directory: FileManager.default.temporaryDirectory, scene: scene, transparent: false)
        #expect(scene.frameCount == 3)
        #expect(scene.duration == 6006.0 / 24000.0)
        #expect(encoder.time(3) == CMTime(value: 6006, timescale: 24000))
        #expect(encoder.time(500000) == CMTime(value: 1001000000, timescale: 24000))
        var broken = scene
        broken.last = .max
        #expect(broken.frameCount == 0)
        #expect(throws: BlenderFailure.self) { try broken.validate() }
        broken.step = 0
        #expect(throws: BlenderFailure.self) { try broken.validate() }
    }

    @Test("A gap or corrupt image fails before the encoder starts")
    func invalidSequence() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let encoder = BlenderMovieEncoder(directory: folder, scene: scene, transparent: false)
        try image(at: encoder.frameURL(1), alpha: false)
        try image(at: encoder.frameURL(3), alpha: false)
        for corrupt in [false, true] {
            if corrupt { try Data([1, 2, 3]).write(to: encoder.frameURL(2)) }
            await #expect(throws: BlenderFailure.self) {
                _ = try await encoder.encode { _ in }
            }
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("render.mov").path))
        }
    }

    @Test("A cancelled render cannot start the background process")
    func cancellation() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BlenderRenderService.render(executable: folder, source: folder, directory: folder,
                                                        scene: scene, transparent: false) { _ in }
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test("Python imports look up bytecode inside the job and never write it",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Blender.app/Contents/MacOS/Blender"),
                   "Requires a local Blender installation"))
    func isolatedBytecode() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("film_studio_probe.py"))
        _ = try await makeFixture(in: folder, script: #"""
        import sys
        from pathlib import Path
        root = Path(__file__).parent
        sys.path.insert(0, str(root))
        import film_studio_probe
        cache = Path(film_studio_probe.__cached__)
        if Path(sys.pycache_prefix).parent.resolve() != root.resolve() or not cache.is_relative_to(sys.pycache_prefix):
            raise RuntimeError(f"Unexpected bytecode lookup path: {cache}")
        if not sys.dont_write_bytecode or cache.exists():
            raise RuntimeError("Python bytecode writes must stay disabled")
        """#)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("__pycache__").path))
    }

    @Test("A gap in a baked cloth simulation prevents movie publication",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Blender.app/Contents/MacOS/Blender"),
                   "Requires a local Blender installation"))
    func missingClothFrame() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Cloth.blend")
        try await checkMissingDependency(in: folder, source: source, missing: "Fabric_000002_00.bphys", fixture: #"""
        import bpy
        from pathlib import Path
        root = Path(__file__).parent
        source = root / "Cloth.blend"
        scene = bpy.context.scene
        scene.name = "Scene"
        scene.frame_end = 3
        bpy.ops.wm.save_as_mainfile(filepath=str(source))
        bpy.ops.mesh.primitive_plane_add()
        bpy.ops.object.modifier_add(type="CLOTH")
        cache = bpy.context.object.modifiers[-1].point_cache
        cache.frame_start, cache.frame_end = 1, 3
        cache.use_disk_cache = True
        cache.name = "Fabric"
        bpy.ops.ptcache.bake_all(bake=True)
        bpy.ops.wm.save_as_mainfile(filepath=str(source))
        (root / "blendcache_Cloth" / "Fabric_000002_00.bphys").unlink()
        """#)
    }

    @Test("A missing animated texture in a selected scene cannot produce replacement footage",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Blender.app/Contents/MacOS/Blender"),
                   "Requires a local Blender installation"))
    func missingTextureFrame() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Sequence.blend")
        try image(at: folder.appendingPathComponent("Surface-0001.png"), alpha: false)
        try image(at: folder.appendingPathComponent("Surface-0003.png"), alpha: false)
        try await checkMissingDependency(in: folder, source: source, missing: "Surface-0002.png", fixture: #"""
        import bpy
        from pathlib import Path
        root = Path(__file__).parent
        scene = bpy.context.scene
        scene.render.engine = "CYCLES"
        scene.cycles.samples = 1
        mat = bpy.data.materials.new("Surface")
        mat.use_nodes = True
        cube = bpy.data.objects["Cube"]
        cube.data.materials.clear()
        cube.data.materials.append(mat)
        tree = mat.node_tree
        tex = tree.nodes.new("ShaderNodeTexImage")
        tex.image = bpy.data.images.load(str(root / "Surface-0001.png"))
        tex.image.source = "SEQUENCE"
        tex.image_user.frame_duration = 3
        tex.image_user.use_auto_refresh = True
        tree.links.new(tex.outputs[0], tree.nodes.get("Principled BSDF").inputs[0])
        bpy.ops.scene.new(type="NEW")
        bpy.ops.wm.save_as_mainfile(filepath=str(root / "Sequence.blend"))
        """#)
    }

    @Test("Only the selected scene's dependencies affect rendering",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Blender.app/Contents/MacOS/Blender"),
                   "Requires a local Blender installation"))
    func selectedScene() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Scenes.blend")
        let texture = folder.appendingPathComponent("Missing.png")
        try image(at: texture, alpha: false)
        let executable = try await makeFixture(in: folder, script: #"""
        import bpy
        from pathlib import Path
        root = Path(__file__).parent
        scene = bpy.context.scene
        scene.name = "Orbit"
        scene.render.engine = "CYCLES"
        scene.cycles.samples = 1
        scene.render.resolution_x, scene.render.resolution_y = 160, 90
        scene.render.resolution_percentage = 100
        scene.render.fps, scene.render.fps_base = 24, 1.001
        scene.frame_start, scene.frame_end, scene.frame_step = 49, 54, 2
        bpy.ops.scene.new(type="NEW")
        bpy.context.scene.name = "Unfinished"
        bpy.ops.mesh.primitive_plane_add()
        material = bpy.data.materials.new("Draft")
        material.use_nodes = True
        bpy.context.object.data.materials.append(material)
        texture = material.node_tree.nodes.new("ShaderNodeTexImage")
        texture.image = bpy.data.images.load(str(root / "Missing.png"))
        bpy.ops.wm.save_as_mainfile(filepath=str(root / "Scenes.blend"))
        """#)
        try FileManager.default.removeItem(at: texture)
        let original = try Data(contentsOf: source)
        let inspection = try await BlenderRenderService.inspect(
            executable: executable, source: source, directory: folder.appendingPathComponent("inspect"))
        #expect(inspection.active.name == "Unfinished")
        let selected = try #require(inspection.scenes.first { $0.name == "Orbit" })
        #expect(selected == scene)
        let result = try await BlenderRenderService.render(
            executable: executable, source: source, directory: folder.appendingPathComponent("job"),
            scene: selected, transparent: true) { _ in }
        #expect(result.frameCount == 3)
        #expect(try Data(contentsOf: source) == original)
    }

    private func makeFixture(in folder: URL, script fixture: String) async throws -> URL {
        let executable = URL(filePath: "/Applications/Blender.app/Contents/MacOS/Blender")
        try await BlenderRenderService.launch(executable: executable, directory: folder,
                                              python: fixture, request: [String: String]())
        return executable
    }

    private func checkMissingDependency(in folder: URL, source: URL, missing: String, fixture: String) async throws {
        let executable = try await makeFixture(in: folder, script: fixture)
        let job = folder.appendingPathComponent("job")
        var settings = scene
        settings.name = "Scene"
        settings.first = 1
        settings.last = 3
        settings.step = 1
        do {
            _ = try await BlenderRenderService.render(executable: executable, source: source, directory: job,
                                                      scene: settings, transparent: false) { _ in }
            Issue.record("Blender accepted footage missing \(missing).")
        } catch let failure as BlenderFailure {
            #expect(failure.localizedDescription.contains(missing))
        }
        #expect(!FileManager.default.fileExists(atPath: job.appendingPathComponent("render.mov").path))
    }

    @Test("Camera skimming holds the rendered image until the next sample arrives")
    @MainActor
    func cameraSkimming() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let encoder = BlenderMovieEncoder(directory: folder, scene: scene, transparent: false)
        for number in 1...scene.frameCount { try image(at: encoder.frameURL(number), alpha: false) }
        let movie = try await encoder.encode { _ in }
        let preview = BlenderCameraPreview()
        let first = BlenderCameraFrame(url: movie.movieURL, time: encoder.time(0))
        let middle = BlenderCameraFrame(url: movie.movieURL, time: encoder.time(1))
        let last = BlenderCameraFrame(url: movie.movieURL, time: encoder.time(2))

        func waitForFrame(_ target: BlenderCameraFrame) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while preview.displayed?.frame != target && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(preview.displayed?.frame == target)
        }

        preview.show(first)
        try await waitForFrame(first)
        let original = try #require(preview.image(for: first))
        #expect(preview.image(for: middle) === original)
        preview.show(middle)
        preview.show(last)
        #expect(preview.image(for: last) === original)
        try await waitForFrame(last)
        #expect(preview.image(for: last) != nil)
        #expect(preview.image(for: nil) == nil)
        #expect(preview.image(for: .init(url: folder.appendingPathComponent("other.mov"), time: .zero)) == nil)
        preview.show(first)
        preview.show(nil)
        #expect(preview.image(for: first) == nil)
    }

    @Test("ProRes round trip preserves fractional timing, color and alpha", arguments: [false, true])
    func movie(transparent: Bool) async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let encoder = BlenderMovieEncoder(directory: folder, scene: scene, transparent: transparent)
        for number in 1...scene.frameCount { try image(at: encoder.frameURL(number), alpha: transparent) }
        let result = try await encoder.encode { _ in }
        #expect(result.frameCount == scene.frameCount)
        #expect(FileManager.default.fileExists(atPath: result.thumbnailURL.path))
        let asset = AVURLAsset(url: result.movieURL)
        #expect(try await asset.load(.duration) == encoder.time(3))
    }
}
