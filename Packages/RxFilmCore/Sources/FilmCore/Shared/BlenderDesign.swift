import Foundation

/// Blender coordinates are Z-up. Euler angles are in degrees, lens in mm, point-light energy in watts.
nonisolated struct BlenderVector: Codable, Equatable, Sendable {
    var x: Double = 0
    var y: Double = 0
    var z: Double = 0

    fileprivate func interpolated(to other: Self, fraction t: Double) -> Self {
        .init(x: x + (other.x - x) * t, y: y + (other.y - y) * t, z: z + (other.z - z) * t)
    }

    fileprivate var isValid: Bool {
        [x, y, z].allSatisfy { $0.isFinite && abs($0) <= 1_000_000 }
    }
}

nonisolated struct BlenderPose: Codable, Equatable, Sendable {
    // The smallest allowed span must survive Blender's Float32 round trip.
    static let orthoScaleRange = Double(Float(0.000001))...1_000_000.0
    static let defaultAperture = 2.8
    static let defaultFocusDistance = 10.0

    var location: BlenderVector = .init()
    var rotation: BlenderVector = .init()
    var scale: BlenderVector = .init(x: 1, y: 1, z: 1)
    var lens: Double = 50
    var energy: Double = 1000
    var orthoScale: Double?
    /// F-number and distance along the optical axis in scene units.
    /// Both absent means depth of field is off, including in older drafts.
    var aperture: Double?
    var focusDistance: Double?
    var usesDepthOfField: Bool { aperture != nil || focusDistance != nil }

    fileprivate func interpolated(to other: Self, fraction t: Double) -> Self {
        var result = Self(location: location.interpolated(to: other.location, fraction: t),
                          rotation: rotation.interpolated(to: other.rotation, fraction: t),
                          scale: scale.interpolated(to: other.scale, fraction: t),
                          lens: lens + (other.lens - lens) * t, energy: energy + (other.energy - energy) * t)
        if let start = orthoScale, let end = other.orthoScale {
            result.orthoScale = start + (end - start) * t
        }
        // Blender holds a Boolean key until the next key while the lens channels vary linearly.
        if usesDepthOfField {
            let f = aperture ?? Self.defaultAperture
            let d = focusDistance ?? Self.defaultFocusDistance
            result.aperture = f + ((other.aperture ?? Self.defaultAperture) - f) * t
            result.focusDistance = d + ((other.focusDistance ?? Self.defaultFocusDistance) - d) * t
        }
        return result
    }

    var isValid: Bool {
        location.isValid && rotation.isValid && scale.isValid
            && (1...100_000).contains(lens) && (0...1_000_000_000).contains(energy)
            && orthoScale.map(Self.orthoScaleRange.contains) != false
            && aperture.map { $0.isFinite && $0 > 0 } != false
            && focusDistance.map { (0...1_000_000).contains($0) } != false
    }
}

nonisolated struct BlenderKeyframe: Codable, Equatable, Sendable {
    var frame: Int
    var pose: BlenderPose
}

nonisolated struct BlenderNode: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case cube, sphere, cylinder, cone, plane, text, camera, light, mesh
    }

    static let defaultText = "Title"
    static let maximumTextLength = 1_000

    var id: UUID = UUID()
    var name: String
    var kind: Kind
    var pose: BlenderPose = .init()
    /// sRGB #RRGGBB
    var color: String = "#86A9F9"
    var keyframes: [BlenderKeyframe] = []
    /// Read-only layout hints from the imported scene. Matrices are column-major.
    var dimensions: BlenderVector?
    var center: BlenderVector?
    /// Orthographic projection's full span along the fitted axis. Older drafts
    /// store only this value, with no corresponding channel in their poses.
    var orthoScale: Double?
    var parentID: UUID?
    var parentInverse: [Double]?
    /// Unindexed triangles. Each vertex is a position relative to center and a normal (six Float32s).
    var preview: Data?
    /// A converted font mesh is valid only for the original string.
    var previewText: String?
    /// The displayed string of a text object, in the film's original language.
    var text: String?

    /// A new object stands upright facing the default camera; text lies flat otherwise.
    static func new(name: String, kind: Kind) -> BlenderNode {
        var node = BlenderNode(name: name, kind: kind)
        if kind == .text {
            node.text = defaultText
            node.pose.rotation.x = 90
            node.color = "#FFFFFF"
        }
        return node
    }

    /// Match Blender's linear channels, including constant extrapolation before and after the keys.
    func pose(at frame: Int) -> BlenderPose { pose(at: Double(frame)) }

    /// Motion blur samples the shutter between whole frames.
    func pose(at frame: Double) -> BlenderPose {
        func resolved(_ sample: BlenderPose) -> BlenderPose {
            var result = sample
            result.orthoScale = sample.orthoScale ?? pose.orthoScale ?? orthoScale
            return result
        }

        var before: BlenderKeyframe?
        var after: BlenderKeyframe?
        for key in keyframes {
            let time = Double(key.frame)
            if time == frame { return resolved(key.pose) }
            if time < frame && key.frame > (before?.frame ?? Int.min) { before = key }
            if time > frame && key.frame < (after?.frame ?? Int.max) { after = key }
        }
        guard let before, let after else { return resolved(before?.pose ?? after?.pose ?? pose) }
        let t = (frame - Double(before.frame)) / (Double(after.frame) - Double(before.frame))
        return resolved(before.pose).interpolated(to: resolved(after.pose), fraction: t)
    }
}

nonisolated struct BlenderDesign: Codable, Equatable, Sendable {
    var scene: BlenderScene
    var nodes: [BlenderNode]
    /// Blender applies shutter duration to the entire scene. Store seconds, not fractions of a frame.
    var shutterSpeed: Double?

    // 72 bytes per triangle. Bound the whole graph as well as each individual
    // object so a detailed prop cannot exhaust the preview for the rest of a shot.
    static let previewTriangles = 320_000
    static let previewTrianglesPerMesh = 16_000

    /// The mesh is already in the .blend. Keep the preview in the local draft only.
    var nodesWithoutPreviews: [BlenderNode] {
        var result = nodes
        for index in result.indices {
            result[index].preview = nil
            result[index].previewText = nil
        }
        return result
    }

    static func starter(scene: BlenderScene) -> Self {
        let camera = BlenderPose(location: .init(x: 6, y: -8, z: 5), rotation: .init(x: 63.435, z: 36.87))
        let light = BlenderPose(location: .init(x: 3, y: -4, z: 5), energy: 1800)
        return Self(scene: scene, nodes: [
            .init(name: "Cube", kind: .cube),
            .init(name: "Camera", kind: .camera, pose: camera),
            .init(name: "Light", kind: .light, pose: light, color: "#FFFFFF"),
        ])
    }

    func validate() throws {
        try scene.validate()
        if let shutterSpeed, !(shutterSpeed > 0 && Float(shutterSpeed * scene.fps).isFinite) {
            throw BlenderFailure("Choose a positive shutter speed.")
        }
        guard scene.name.isBlenderName else { throw BlenderFailure("Choose a valid 3D scene name (1–63 UTF-8 bytes).") }
        guard Set(nodes.map(\.id)).count == nodes.count,
              Set(nodes.map(\.name)).count == nodes.count else {
            throw BlenderFailure("Each 3D object needs a unique ID and name.")
        }
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var verified = Set<UUID>()
        var remaining = Self.previewTriangles
        for node in nodes {
            guard node.name.isBlenderName else { throw BlenderFailure("Choose a 3D object name (1–63 UTF-8 bytes).") }
            guard node.color.count == 7, node.color.first == "#",
                  node.color.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw BlenderFailure("Use a #RRGGBB color for \(node.name).")
            }
            guard node.pose.isValid, node.keyframes.allSatisfy({ $0.pose.isValid }) else {
                throw BlenderFailure("Check the transforms, camera settings, and light power for \(node.name).")
            }
            if node.kind != .camera, node.pose.usesDepthOfField || node.keyframes.contains(where: { $0.pose.usesDepthOfField }) {
                throw BlenderFailure("Only cameras have aperture and focus settings.")
            }
            guard Set(node.keyframes.map(\.frame)).count == node.keyframes.count,
                  node.keyframes.allSatisfy({ (scene.first...scene.last).contains($0.frame) }) else {
                throw BlenderFailure("Use one pose per frame within the scene range for \(node.name).")
            }
            // A cached draft is user-provided data. Never hand a cycle or a malformed buffer to SceneKit.
            var lineage = Set<UUID>()
            var next: UUID? = node.id
            while let id = next, !verified.contains(id) {
                guard let item = byID[id], lineage.insert(id).inserted else {
                    throw BlenderFailure("Check the parent hierarchy of \(node.name).")
                }
                next = item.parentID
            }
            verified.formUnion(lineage)
            if let matrix = node.parentInverse {
                guard node.parentID != nil, matrix.count == 16,
                      matrix.allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }),
                      abs(matrix[3]) < 1e-5, abs(matrix[7]) < 1e-5, abs(matrix[11]) < 1e-5,
                      abs(matrix[15] - 1) < 1e-5 else {
                    throw BlenderFailure("Invalid parent transform for \(node.name).")
                }
            }
            if let bounds = node.dimensions {
                guard bounds.isValid, bounds.x >= 0, bounds.y >= 0, bounds.z >= 0 else {
                    throw BlenderFailure("Invalid bounds for \(node.name).")
                }
            }
            guard node.center?.isValid != false else { throw BlenderFailure("Invalid center for \(node.name).") }
            if let scale = node.orthoScale {
                guard node.kind == .camera, BlenderPose.orthoScaleRange.contains(scale) else {
                    throw BlenderFailure("Invalid orthographic scale for \(node.name).")
                }
            } else if node.pose.orthoScale != nil || node.keyframes.contains(where: { $0.pose.orthoScale != nil }) {
                throw BlenderFailure("Only orthographic cameras have a scale channel.")
            }
            if let body = node.previewText {
                guard node.kind == .text, node.preview != nil else {
                    throw BlenderFailure("Invalid text preview for \(node.name).")
                }
                try Self.validate(text: body, name: node.name)
            }
            if node.kind == .text {
                guard let text = node.text else { throw BlenderFailure("Enter text for \(node.name).") }
                try Self.validate(text: text, name: node.name)
            } else if node.text != nil {
                throw BlenderFailure("Only text objects have text. Remove it from \(node.name).")
            }
            if let preview = node.preview {
                let bytesPerTriangle = 3 * 6 * MemoryLayout<Float>.size
                let count = preview.count / bytesPerTriangle
                guard node.kind == .mesh || node.previewText != nil,
                      count > 0, count <= min(Self.previewTrianglesPerMesh, remaining),
                      preview.count.isMultiple(of: bytesPerTriangle), preview.withUnsafeBytes({ bytes in
                          stride(from: 0, to: bytes.count, by: MemoryLayout<Float>.size).allSatisfy {
                              abs(bytes.loadUnaligned(fromByteOffset: $0, as: Float.self)) <= 1_000_000
                          }
                      }) else {
                    throw BlenderFailure("Invalid mesh preview for \(node.name).")
                }
                remaining -= count
            }
        }
    }
}

extension BlenderDesign {
    /// Shared by the editor, translations and agent tools.
    static func validate(text: String, name: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= BlenderNode.maximumTextLength,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" })
        else {
            throw BlenderFailure("Use 1–\(BlenderNode.maximumTextLength) characters of text for \(name), without control characters.")
        }
    }

    var textNodes: [BlenderNode] { nodes.filter { $0.kind == .text } }
}

private extension String {
    nonisolated var isBlenderName: Bool {
        !trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && utf8.count <= 63
            && rangeOfCharacter(from: .controlCharacters) == nil
    }
}

/// The editor and the export service read the same saved scene independently of
/// its last successful movie. Only editing the scene changes its revision.
nonisolated struct RealityFilmDraft: Codable, Sendable {
    let realityKit: BlenderDesign
    let revision: UUID
    var rendered: Bool
    /// The last published movie survives edits until the next successful render.
    var movieByteCount: Int64?

    init(design: BlenderDesign, revision: UUID = UUID(), rendered: Bool = false) {
        self.realityKit = design
        self.revision = revision
        self.rendered = rendered
    }
}

extension ImportedAsset {
    var realityDraft: RealityFilmDraft? {
        guard !isBlender, kindEnum == .video, let captureMetadata else { return nil }
        return try? JSONDecoder().decode(RealityFilmDraft.self, from: captureMetadata)
    }
}
