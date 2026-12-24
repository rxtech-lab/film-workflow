import AppKit
import RealityKit
import VideoEditorCore
import simd

extension RealityFilm {
    /// Expand the starter into ordinary editor objects. The editor is Z-up,
    /// so a preset's (x, y, z) becomes (x, -z, y) in the saved scene.
    func editableDesign() -> BlenderDesign {
        let scene = BlenderScene(name: "Scene", first: 1, last: fps * seconds, step: 1,
                                 fpsNumerator: fps, fpsDenominator: 1, width: width, height: height)
        let color = switch finish {
        case .copper: "#FF9500"
        case .ocean: "#007AFF"
        case .jade: "#00C7BE"
        }
        var nodes: [BlenderNode] = []
        func add(_ name: String, _ kind: BlenderNode.Kind, size: BlenderVector,
                 at point: BlenderVector = .init(), white: Bool = false) {
            // Offset the geometry from the spin axis to get an exact orbit
            // using only two editable rotation keys, even for multiple turns.
            let center = BlenderVector(x: point.x / size.x, y: point.y / size.y, z: point.z / size.z)
            let pose = BlenderPose(rotation: .init(z: 0.55 * 180 / .pi), scale: size)
            var node = BlenderNode(name: name, kind: kind, pose: pose, color: white ? "#FFFFFF" : color, center: center)
            if turns != 0, scene.frameCount > 1 {
                var end = pose
                // The loop boundary is one sample beyond the final frame.
                end.rotation.z += turns * 360 * Double(scene.frameCount - 1) / Double(scene.frameCount)
                node.keyframes = [.init(frame: scene.first, pose: pose), .init(frame: scene.last, pose: end)]
            }
            nodes.append(node)
        }
        switch subject {
        case .cube:
            add("Cube", .cube, size: .init(x: 0.825, y: 0.825, z: 0.825))
        case .orbit:
            add("Sphere", .sphere, size: .init(x: 0.74, y: 0.74, z: 0.74))
            for index in 0..<12 {
                let a = Double(index) * .pi / 6
                let radius = 0.07 + Double(index) * 0.012
                add("Satellite \(index + 1)", .sphere, size: .init(x: radius, y: radius, z: radius),
                    at: .init(x: 1.42 * cos(a), y: -1.25 * sin(a), z: 0.52 * sin(a)), white: true)
            }
        case .pillars:
            for index in 0..<10 {
                let a = Double(index) * .pi / 5
                let height = 0.45 + Double(index) * 0.18
                add("Pillar \(index + 1)", .cube, size: .init(x: 0.2, y: 0.2, z: height / 2),
                    at: .init(x: cos(a), y: -sin(a), z: height / 2 - 1), white: !index.isMultiple(of: 2))
            }
        }

        let angle = elevation * .pi / 180
        // The preset specifies a vertical 42° FOV. The editor fits a 36 mm
        // sensor across the longer edge. Back up the camera for very wide
        // frames when the lens would be below the editor's 1 mm minimum.
        let targetLens = 18 / tan(21 * Double.pi / 180) * min(1, Double(height) / Double(width))
        let lens = max(1, targetLens)
        let radius = distance * max(1, Double(height) / Double(width)) * lens / targetLens
        let camera = BlenderPose(location: .init(y: -radius * cos(angle), z: radius * sin(angle)),
                                 rotation: .init(x: 90 - elevation), lens: lens)
        nodes.append(.init(name: "Camera", kind: .camera, pose: camera))
        nodes.append(.init(name: "Key Light", kind: .light,
                           pose: .init(location: .init(x: -3, y: -3, z: 4), energy: 1250), color: "#FFFFFF"))
        nodes.append(.init(name: "Rim Light", kind: .light,
                           pose: .init(location: .init(x: 3, y: 3, z: 2), energy: 570), color: "#FFFFFF"))
        nodes.append(.init(name: "Fill Light", kind: .light,
                           pose: .init(location: .init(x: 3, y: -4, z: 1), energy: 250), color: "#E6F1FF"))
        return BlenderDesign(scene: scene, nodes: nodes)
    }
}

private extension BlenderVector {
    var floats: SIMD3<Float> { SIMD3(Float(x), Float(y), Float(z)) }
}

/// Build meshes once per render. Both the editor and RealityKit cameras look
/// down local −Z, so the renderer can keep the editor's world coordinates.
@MainActor
final class RealityFilmGraph {
    /// RealityKit has no lens or shutter. Average passes across both instead.
    nonisolated static let samples = 64

    private let objects: [(node: BlenderNode, entity: Entity)]
    private let camera: BlenderNode
    private let aspect: Double
    /// Frames the shutter stays open, or zero when nothing can move.
    private let shutter: Double

    init(design: BlenderDesign, renderer: RealityRenderer) throws {
        objects = try design.nodes.map { node in
            guard node.parentID == nil, node.orthoScale == nil else {
                throw BlenderFailure("RealityKit requires unparented objects and perspective cameras.")
            }
            let entity: Entity
            let color = NSColor(hex: node.color) ?? .white
            switch node.kind {
            case .camera:
                entity = Entity()
            case .light:
                let light = PointLight()
                light.light.color = color
                light.light.attenuationRadius = 100
                entity = light
            default:
                entity = Entity()
                entity.addChild(try Self.model(for: node, color: color))
            }
            return (node, entity)
        }
        guard let active = objects.first(where: { $0.node.kind == .camera }) else {
            throw BlenderFailure("Add a camera before rendering this 3D film.")
        }
        camera = active.node
        aspect = Double(design.scene.width) / Double(design.scene.height)
        shutter = design.nodes.contains { $0.keyframes.count > 1 } ? (design.shutterSpeed ?? 0) * design.scene.fps : 0
        renderer.entities.append(contentsOf: objects.map { $0.entity })
        renderer.activeCamera = active.entity
    }

    private static func model(for node: BlenderNode, color: NSColor) throws -> ModelEntity {
        let mesh: MeshResource
        switch node.kind {
        case .cube: mesh = .generateBox(size: 2, cornerRadius: 0.15)
        case .sphere: mesh = .generateSphere(radius: 1)
        case .cylinder: mesh = .generateCylinder(height: 2, radius: 1)
        case .cone: mesh = .generateCone(height: 2, radius: 1)
        case .plane: mesh = .generatePlane(width: 2, height: 2)
        case .text:
            mesh = .generateText(node.text ?? "", extrusionDepth: 1,
                                 font: .systemFont(ofSize: 10, weight: .semibold), alignment: .center)
        case .mesh, .camera, .light:
            throw BlenderFailure("Unsupported RealityKit geometry in \(node.name).")
        }
        var material = SimpleMaterial(color: color, roughness: 0.32, isMetallic: false)
        material.faceCulling = .none
        let model = ModelEntity(mesh: mesh, materials: [material])
        model.position = node.center?.floats ?? .zero
        if node.kind == .cone || node.kind == .cylinder {
            model.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        } else if node.kind == .text {
            model.scale = .init(repeating: 0.1)
            model.position -= mesh.bounds.center * model.scale
        }
        return model
    }

    func sampleCount(at frame: Int) -> Int {
        shutter > 0 || camera.pose(at: frame).usesDepthOfField ? Self.samples : 1
    }

    /// Pose the scene for one pass. Blender centers the shutter on the frame.
    func apply(frame: Int, sample: Int = 0, of count: Int = 1) {
        let time = Double(frame) + shutter * ((Double(sample) + 0.5) / Double(count) - 0.5)
        for (node, entity) in objects {
            let pose = node.pose(at: time)
            entity.transform = Transform(scale: pose.scale.floats,
                                         rotation: simd_quatf(vector: SIMD4<Float>(pose.orientation.vector)),
                                         translation: pose.location.floats)
            if node.id == camera.id {
                aim(entity, pose: pose, lens: count > 1 ? Self.lensPoint(sample, of: count) : .zero)
            } else if let light = entity as? PointLight {
                // Convert radiant power (W) to luminous flux (lm) for a white point source.
                light.light.intensity = Float(pose.energy * 683)
            }
        }
    }

    /// Spread points evenly over the unit disk. Reversing the bits of the index
    /// keeps a point's position on the lens independent of its shutter time.
    nonisolated static func lensPoint(_ sample: Int, of count: Int) -> SIMD2<Double> {
        let bits = count.trailingZeroBitCount
        let index = (0..<bits).reduce(0) { $0 << 1 | (sample >> $1 & 1) }
        let radius = ((Double(index) + 0.5) / Double(count)).squareRoot()
        let angle = Double(index) * .pi * (3 - 5.0.squareRoot())
        return SIMD2(cos(angle), sin(angle)) * radius
    }

    /// Offset the camera across its aperture and skew the frustum by the same
    /// amount, so every pass agrees on the plane in focus.
    private func aim(_ entity: Entity, pose: BlenderPose, lens: SIMD2<Double>) {
        // The 36 mm sensor spans the longer edge of the frame.
        let zoom = pose.lens / 18
        let scale = SIMD2(zoom * max(1, 1 / aspect), zoom * max(1, aspect))
        var skew = SIMD2<Double>.zero
        if pose.usesDepthOfField {
            // Scene units are meters and the focal length is in millimeters.
            let radius = pose.lens / 1000 / (2 * (pose.aperture ?? BlenderPose.defaultAperture))
            let offset = lens * radius
            let distance = max(Self.near, pose.focusDistance ?? BlenderPose.defaultFocusDistance)
            entity.position += entity.orientation.act([Float(offset.x), Float(offset.y), 0])
            skew = scale * offset / distance
        }
        // Reversed depth with an infinite far plane, as in PerspectiveCameraComponent.
        entity.components.set(ProjectiveTransformCameraComponent(projectionMatrix: float4x4(
            [Float(scale.x), 0, 0, 0], [0, Float(scale.y), 0, 0],
            [Float(-skew.x), Float(-skew.y), 0, -1], [0, 0, Float(Self.near), 0]
        )))
    }

    private static let near = 0.01
}
