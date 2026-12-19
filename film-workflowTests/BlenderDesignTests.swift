import Foundation
import Testing
@testable import film_workflow

@Suite("Blender scene authoring", .serialized)
struct BlenderDesignTests {
    private let scene = BlenderScene(name: "Shot", first: 1, last: 11, step: 1,
                                     fpsNumerator: 24_000, fpsDenominator: 1001, width: 160, height: 90)

    @Test("Linear poses hold the end values and preserve full turns")
    func sampling() {
        let first = BlenderPose(location: .init(x: -2), lens: 30, energy: 200)
        let last = BlenderPose(location: .init(x: 4), rotation: .init(z: 360),
                               scale: .init(x: 2, y: 1, z: 1), lens: 60, energy: 800)
        var node = BlenderNode(name: "Camera", kind: .camera, pose: first)
        #expect(node.pose(at: 11) == first)
        node.keyframes = [.init(frame: 11, pose: last), .init(frame: 1, pose: first)]
        #expect(node.pose(at: -1) == first)
        #expect(node.pose(at: 1) == first)
        #expect(node.pose(at: 6) == BlenderPose(location: .init(x: 1), rotation: .init(z: 180),
                                               scale: .init(x: 1.5, y: 1, z: 1), lens: 45, energy: 500))
        #expect(node.pose(at: 13) == last)
    }

    @Test("Reject invalid names, identity collisions, malformed colors and out-of-range or repeated keys")
    func validation() throws {
        let draft = BlenderDesign.starter(scene: scene)
        try draft.validate()
        let saved = try JSONEncoder().encode(draft)
        #expect(try JSONDecoder().decode(BlenderDesign.self, from: saved) == draft)
        func reject(_ mutate: (inout BlenderDesign) -> Void) {
            var invalid = draft
            mutate(&invalid)
            #expect(throws: BlenderFailure.self) { try invalid.validate() }
        }
        reject { $0.nodes[0].name = " " }
        reject { $0.nodes[0].name = $0.nodes[1].name }
        reject { $0.nodes[0].id = $0.nodes[1].id }
        reject { $0.nodes[0].color = "#99999Z" }
        reject { $0.nodes[0].pose.rotation.z = .infinity }
        reject { $0.nodes[0].keyframes = [.init(frame: 12, pose: .init())] }
        reject { $0.nodes[0].keyframes = Array(repeating: .init(frame: 3, pose: .init()), count: 2) }
        reject { $0.nodes[0].parentID = UUID() }
        reject {
            $0.nodes[0].parentID = $0.nodes[1].id
            $0.nodes[1].parentID = $0.nodes[0].id
        }
        reject {
            $0.nodes[1].parentID = $0.nodes[0].id
            $0.nodes[1].parentInverse = Array(repeating: 0, count: 16)
        }
        reject { $0.nodes[0].dimensions = .init(x: -2) }
        reject { $0.nodes[0].center = .init(y: .nan) }
        reject { $0.nodes[0].orthoScale = 16 }
        reject { $0.nodes[1].orthoScale = 0 }
        reject { $0.nodes[1].pose.orthoScale = 12 }
        reject {
            $0.nodes[1].orthoScale = 16
            $0.nodes[1].keyframes = [.init(frame: 1, pose: .init(orthoScale: 0))]
        }
        reject { $0.nodes[0] = .init(name: "Sign", kind: .text, previewText: "A", text: "A") }
        reject { $0.nodes[0] = .init(name: "Sign", kind: .text, preview: Data(count: 72), text: "A") }
        reject {
            $0.nodes[0].kind = .mesh
            $0.nodes[0].preview = Data(repeating: 0, count: 71)
        }
        reject {
            $0.nodes[0].kind = .mesh
            $0.nodes[0].preview = Data(repeating: 0xff, count: 72)
        }
    }

    @Test("Multiple detailed props can exceed the old scene budget while each mesh stays bounded")
    func previewBudget() throws {
        let wheel = Data(count: 8_000 * 72)
        var design = BlenderDesign(scene: scene, nodes: (1...4).map {
            BlenderNode(name: "Wheel \($0)", kind: .mesh, preview: wheel)
        })
        try design.validate()
        design.nodes[0].preview = Data(count: (BlenderDesign.previewTrianglesPerMesh + 1) * 72)
        #expect(throws: BlenderFailure.self) { try design.validate() }
    }

    private func directory() -> URL {
        let base = ProcessInfo.processInfo.environment["RXFILM_BLENDER_TEST_ROOT"].map { URL(filePath: $0) }
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("BlenderDesign-\(UUID())")
    }

    @Test("Real .blend camera animation survives a save, edit and separate save without modifying the first file",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Blender.app/Contents/MacOS/Blender"),
                   "Requires a local Blender installation"))
    func roundTrip() async throws {
        let installation = try BlenderProvider.validate(URL(filePath: "/Applications/Blender.app"))
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var design = BlenderDesign.starter(scene: scene)
        let cameraIndex = try #require(design.nodes.firstIndex { $0.kind == .camera })
        let camera = design.nodes[cameraIndex]
        var end = camera.pose
        end.lens = 80
        end.location.x = 8
        design.nodes[cameraIndex].keyframes = [.init(frame: 1, pose: camera.pose), .init(frame: 11, pose: end)]
        let original = try await BlenderDesignService.write(design, replacing: nil, installation: installation,
                                                             source: nil, directory: folder.appendingPathComponent("create"))
        let bytes = try Data(contentsOf: original)
        let read = try await BlenderDesignService.read(installation: installation, source: original,
                                                       directory: folder.appendingPathComponent("read"), scene: nil)
        #expect(read.scene == scene)
        #expect(read.nodes.first?.id == camera.id)
        #expect(read.nodes.first?.pose(at: 6).lens == 65)
        #expect(read.nodes.first?.pose(at: 6).location.x == 7)
        var edit = read
        edit.nodes[0].keyframes[1].pose.lens = 90
        edit.nodes[0].keyframes[1].frame = 9
        edit.scene.width = 192
        edit.nodes.append(.init(name: "Title ' \" / 球", kind: .sphere, color: "#2288CC"))
        let copy = try await BlenderDesignService.write(edit, replacing: read, installation: installation,
                                                         source: original, directory: folder.appendingPathComponent("save"))
        let check = try await BlenderDesignService.read(installation: installation, source: copy,
                                                        directory: folder.appendingPathComponent("reopen"), scene: scene)
        #expect(check.scene == edit.scene)
        #expect(check.nodes.first?.keyframes.map(\.frame) == [1, 9])
        #expect(check.nodes.first?.pose(at: 5).lens == 70)
        #expect(check.nodes.first(where: { $0.kind == .sphere }) == edit.nodes.last)
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test("Orthographic zoom survives saving mixed camera keys from a Blender file",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Blender.app/Contents/MacOS/Blender"),
                   "Requires a local Blender installation"))
    func orthographicZoom() async throws {
        let installation = try BlenderProvider.validate(URL(filePath: "/Applications/Blender.app"))
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await BlenderRenderService.launch(executable: installation.executableURL, directory: folder, python: #"""
        import bpy
        from pathlib import Path
        camera = bpy.context.scene.camera
        camera.data.type = "ORTHO"
        bpy.context.preferences.edit.keyframe_new_interpolation_type = "LINEAR"
        for frame, scale in [(1, 16), (11, 8)]:
            camera.data.ortho_scale = scale
            camera.data.keyframe_insert(data_path="ortho_scale", frame=frame)
        camera.keyframe_insert(data_path="location", frame=6)
        bpy.ops.wm.save_as_mainfile(filepath=str(Path(__file__).parent / "Zoom.blend"))
        """#, request: [String: String]())
        let file = folder.appendingPathComponent("Zoom.blend")
        let read = try await BlenderDesignService.read(installation: installation, source: file,
                                                       directory: folder.appendingPathComponent("read"), scene: nil)
        let camera = try #require(read.nodes.first)
        try #require(camera.keyframes.map(\.frame) == [1, 6, 11])
        #expect(camera.keyframes.compactMap { $0.pose.orthoScale } == [16, 12, 8])

        var edit = read
        edit.nodes[0].keyframes[2].pose.orthoScale = 4
        let copy = try await BlenderDesignService.write(edit, replacing: read, installation: installation,
                                                         source: file, directory: folder.appendingPathComponent("save"))
        let check = try await BlenderDesignService.read(installation: installation, source: copy,
                                                        directory: folder.appendingPathComponent("reopen"), scene: nil)
        let reopened = try #require(check.nodes.first)
        #expect(reopened.keyframes == edit.nodes[0].keyframes)
        #expect(reopened.pose(at: 6).orthoScale == 12)
    }

    @Test("Imported mesh previews preserve parent transforms and stay out of outgoing payloads",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Blender.app/Contents/MacOS/Blender"),
                   "Requires a local Blender installation"))
    func importedMesh() async throws {
        let installation = try BlenderProvider.validate(URL(filePath: "/Applications/Blender.app"))
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await BlenderRenderService.launch(executable: installation.executableURL, directory: folder, python: #"""
        import bpy
        from pathlib import Path
        cube = bpy.data.objects["Cube"]
        bpy.ops.object.empty_add(location=(5, 0, 0))
        cube.parent = bpy.context.object
        cube.matrix_parent_inverse = cube.parent.matrix_world.inverted()
        bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=6)
        camera = bpy.context.scene.camera.data
        camera.type = "ORTHO"
        camera.ortho_scale = 16
        bpy.ops.object.text_add()
        bpy.context.object.data.body = "Pitstop"
        bpy.ops.curve.primitive_bezier_curve_add()
        bpy.context.object.name = "Hose"
        bpy.context.object.data.bevel_depth = 0.05
        bpy.ops.wm.save_as_mainfile(filepath=str(Path(__file__).parent / "Imported.blend"))
        """#, request: [String: String]())
        let file = folder.appendingPathComponent("Imported.blend")
        let read = try await BlenderDesignService.read(installation: installation, source: file,
                                                       directory: folder.appendingPathComponent("read"), scene: nil)
        let cube = try #require(read.nodes.first { $0.name == "Cube" })
        #expect(cube.kind == .mesh)
        #expect(cube.preview?.count == 12 * 72)
        #expect(cube.parentID == read.nodes.first(where: { $0.name == "Empty" })?.id)
        #expect(cube.parentInverse?[12] == -5)
        let sphere = try #require(read.nodes.first { $0.name == "Icosphere" })
        #expect(sphere.preview == nil)
        #expect(sphere.dimensions != nil)
        #expect(read.nodes.first(where: { $0.kind == .camera })?.orthoScale == 16)
        let sign = try #require(read.textNodes.first)
        #expect(sign.previewText == "Pitstop")
        #expect(sign.dimensions != nil && sign.center != nil)
        #expect(sign.preview != nil)
        #expect(read.nodes.first(where: { $0.name == "Hose" })?.preview != nil)
        #expect(read.nodesWithoutPreviews.allSatisfy { $0.preview == nil && $0.previewText == nil })
    }
}
