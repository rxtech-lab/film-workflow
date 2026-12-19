import Foundation

/// The caller owns a fresh job directory. Edits are applied to a copy and never saved over a linked file.
nonisolated enum BlenderDesignService {
    private struct Request: Encodable {
        var source: String?
        var scene: String?
        var design: BlenderDesign?
        var previous: BlenderDesign?
        var previewTriangles = BlenderDesign.previewTriangles
        var previewTrianglesPerMesh = BlenderDesign.previewTrianglesPerMesh
        /// Font files for text objects whose script the built-in font lacks, by node ID.
        var fonts: [String: String] = [:]
    }

    @concurrent static func read(
        installation: BlenderInstallation, source: URL, directory: URL, scene: BlenderScene?
    ) async throws -> BlenderDesign {
        try await run(Request(source: source.path, scene: scene?.name), installation: installation, directory: directory)
        let data = try Data(contentsOf: directory.appendingPathComponent("design.json"))
        let design = try JSONDecoder().decode(BlenderDesign.self, from: data)
        try design.validate()
        return design
    }

    @concurrent static func write(
        _ design: BlenderDesign, replacing previous: BlenderDesign?, installation: BlenderInstallation,
        source: URL?, directory: URL
    ) async throws -> URL {
        try design.validate()
        guard (previous == nil) == (source == nil) else { throw BlenderFailure("Reload the 3D scene before saving.") }
        guard design.nodes.contains(where: { $0.kind == .camera }) else {
            throw BlenderFailure("Add a camera to the scene before saving.")
        }
        let original = Dictionary(grouping: previous?.nodes ?? [], by: \.id)
        for node in design.nodes {
            if let existing = original[node.id]?.first {
                guard existing.kind == node.kind else {
                    throw BlenderFailure("To change the shape of \(node.name), replace it with a new object.")
                }
            } else if node.kind == .mesh {
                throw BlenderFailure("Custom meshes must be imported from Blender.")
            }
        }
        func payload(_ value: BlenderDesign) -> BlenderDesign {
            var result = value
            result.nodes = value.nodesWithoutPreviews
            return result
        }
        var request = Request(source: source?.path, scene: previous?.scene.name,
                              design: payload(design), previous: previous.map(payload))
        for node in design.textNodes {
            request.fonts[node.id.uuidString] = BlenderTextFont.path(for: node.text ?? "")
        }
        try await run(request, installation: installation, directory: directory)
        let output = directory.appendingPathComponent("Scene.blend")
        guard let file = BlenderFingerprint(output), file.size > 0 else {
            throw BlenderFailure("Blender didn’t save the scene.")
        }
        return output
    }

    private static func run(_ request: Request, installation: BlenderInstallation, directory: URL) async throws {
        try Task.checkCancellation()
        let checked = try BlenderProvider.validate(installation.appURL, fullCheck: true)
        try await BlenderRenderService.launch(executable: checked.executableURL, directory: directory,
                                              python: python, request: request)
    }
}
