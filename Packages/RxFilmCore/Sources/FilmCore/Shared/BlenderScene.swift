import Foundation

/// FPS is the Blender scene rate. Each encoded image spans `step` scene frames.
nonisolated struct BlenderScene: Codable, Equatable, Sendable {
    var name: String
    var first: Int
    var last: Int
    var step: Int
    var fpsNumerator: Int
    var fpsDenominator: Int
    var width: Int
    var height: Int

    var frameCount: Int {
        guard (0...1_048_574).contains(first), (first...1_048_574).contains(last),
              (1...1_048_574).contains(step) else { return 0 }
        return (last - first) / step + 1
    }
    var fps: Double { Double(fpsNumerator) / Double(max(1, fpsDenominator)) }
    var duration: Double { fps > 0 ? Double(frameCount) * Double(step) / fps : 0 }

    func validate() throws {
        guard frameCount > 0, !name.isEmpty,
              (1...Int(Int32.max)).contains(fpsNumerator), (1...Int(Int32.max)).contains(fpsDenominator),
              (4...16384).contains(width), (4...16384).contains(height) else {
            throw BlenderFailure("Check the 3D scene name, frame range, frame rate and output dimensions (4–16384 px).")
        }
    }
}

nonisolated struct BlenderInspection: Sendable {
    let active: BlenderScene
    let scenes: [BlenderScene]
    let thumbnailURL: URL?
}
