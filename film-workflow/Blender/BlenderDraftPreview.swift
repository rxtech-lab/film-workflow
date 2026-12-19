import AppKit
import Metal
import SceneKit
import SwiftData
import VideoEditorCore

extension ImportedAsset {
    /// Before the movie exists, sample the same camera and keyframes as the scene editor.
    func blenderDraftPreviewSource() -> LibPreviewSource? {
        guard let link = blenderLink, let scene = link.scene, (try? scene.validate()) != nil,
              let fingerprint = BlenderFingerprint(blenderSourceURL()) else { return nil }
        let revision = "draft:\(id):\(externalSourceData.hashValue):\(fingerprint.inode):\(fingerprint.changed):\(fingerprint.changedNanos)"
        let poster = LibPreviewSource.file(id: clipSource.id, kind: .image, mediaURL: nil,
                                           thumbnailURL: thumbnailURL, duration: nil)
        let texts = link.translation(link.activeLanguage ?? "")?.texts ?? [:]
        return LibPreviewSource(id: clipSource.id, revision: revision, duration: scene.duration,
                                isTemporal: true, canScrub: true) { [weak self] time, size in
            if let self, !self.isDeleted, let renderer = await BlenderDraftPreview.renderer(
                for: self, revision: revision, fingerprint: fingerprint, scene: scene, texts: texts
            ), !Task.isCancelled, let image = await renderer.image(at: time, maximumSize: size) {
                return image
            }
            return await poster.thumbnail(at: 0, maximumSize: size)
        }
    }
}

/// Several tiles and the viewer can request the same draft concurrently. Share
/// one validated read per revision, even when an individual hover is cancelled.
@MainActor
private final class BlenderDraftPreview {
    private static let cache: NSCache<NSString, BlenderDraftPreview> = {
        let cache = NSCache<NSString, BlenderDraftPreview>()
        cache.countLimit = 8
        return cache
    }()

    private let load: Task<BlenderDraftRenderer?, Never>

    private init(asset: ImportedAsset, fingerprint: BlenderFingerprint, scene: BlenderScene, texts: [String: String]) {
        load = Task {
            try? await RenderQueue.shared.run(.thumbnail, title: asset.name) { @MainActor _ in
                let draft = try await BlenderAuthoring.load(asset)
                guard draft.fingerprint == fingerprint, draft.design.scene.name == scene.name else { return nil }
                var design = draft.design
                // A render override can narrow the range without changing the saved keyframes.
                design.scene = scene
                for index in design.nodes.indices where design.nodes[index].kind == .text {
                    if let text = texts[design.nodes[index].id.uuidString] {
                        try BlenderDesign.validate(text: text, name: design.nodes[index].name)
                        design.nodes[index].text = text
                    }
                }
                return BlenderDraftRenderer(design: design)
            }
        }
    }

    static func renderer(for asset: ImportedAsset, revision: String, fingerprint: BlenderFingerprint,
                         scene: BlenderScene, texts: [String: String]) async -> BlenderDraftRenderer? {
        let key = revision as NSString
        if let preview = cache.object(forKey: key) { return await preview.load.value }
        let preview = BlenderDraftPreview(asset: asset, fingerprint: fingerprint, scene: scene, texts: texts)
        cache.setObject(preview, forKey: key)
        // A very large external .blend may require Blender to extract the draft.
        // Fall back to the saved poster if that process stalls.
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            preview.load.cancel()
        }
        defer { timeout.cancel() }
        return await preview.load.value
    }
}

extension BlenderScene {
    func previewFrame(at seconds: TimeInterval) -> Int {
        guard frameCount > 0, fps > 0, seconds.isFinite else { return first }
        let sample = floor(max(0, seconds) * fps / Double(step) + 1e-9)
        return first + Int(min(Double(frameCount - 1), sample)) * step
    }
}

/// Own the mutable SceneKit graph off the UI thread and reuse its meshes and renderer.
private actor BlenderDraftRenderer {
    private let design: BlenderDesign
    private lazy var graph = BlenderSceneGraph()
    private lazy var renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)

    init(design: BlenderDesign) {
        self.design = design
    }

    func image(at time: TimeInterval, maximumSize: CGSize) -> CGImage? {
        guard !Task.isCancelled, maximumSize.width > 0, maximumSize.height > 0 else { return nil }
        let scene = design.scene
        let scale = min(1, maximumSize.width / CGFloat(scene.width), maximumSize.height / CGFloat(scene.height))
        let size = CGSize(width: max(1, (CGFloat(scene.width) * scale).rounded()),
                          height: max(1, (CGFloat(scene.height) * scale).rounded()))
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        graph.apply(design, frame: scene.previewFrame(at: time), cameraView: true)
        if renderer.scene == nil {
            renderer.scene = graph.scene
            renderer.pointOfView = graph.previewCamera(for: design)
        }
        SCNTransaction.commit()
        guard !Task.isCancelled else { return nil }
        let image = renderer.snapshot(atTime: time, with: size, antialiasingMode: .multisampling2X)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
