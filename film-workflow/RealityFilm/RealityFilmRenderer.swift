#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AVFoundation
import CoreImage
import Metal
import MetalPerformanceShaders
import RealityKit
import SwiftData

/// Starting parameters for new scenes and the metadata format of older takes.
struct RealityFilm: Codable, Equatable {
    enum Subject: String, Codable, CaseIterable { case cube, orbit, pillars }
    enum Finish: String, Codable, CaseIterable { case copper, ocean, jade }
    var subject = Subject.orbit
    var finish = Finish.copper
    var elevation = 18.0
    var distance = 5.0
    var turns = 1.0
    var width: Int
    var height: Int
    var fps: Int
    var seconds = 3

    var valid: Bool {
        (64...4096).contains(width) && (64...4096).contains(height)
            && width.isMultiple(of: 2) && height.isMultiple(of: 2)
            && (1...120).contains(fps) && (1...30).contains(seconds)
            && (0...70).contains(elevation) && (3...10).contains(distance) && (-3...3).contains(turns)
    }

    func publish(name: String, groupID: UUID?, context: ModelContext, progress: (Double) -> Void) async throws -> ImportedAsset {
        guard valid else { throw BlenderFailure("Check the camera and movie dimensions.") }
        let storage = ProjectStorage.forContainer(context.container)
        let filename = UUID().uuidString + ".mov"
        let path = ProjectStorage.MediaKind.imported.rawValue + "/" + filename
        let url = storage.absoluteURL(for: path)
        let asset = ImportedAsset(name: name, kind: .video, originalPath: filename)
        asset.relativePath = path
        asset.groupID = groupID
        asset.captureMetadata = try JSONEncoder().encode(self)
        do {
            let renderer = try RealityFilmRenderer(self)
            try await renderer.write(to: url, progress: progress)
            try Task.checkCancellation()
            await MediaImporter.probe(asset, mediaURL: url, kind: .video, storage: storage)
            try Task.checkCancellation()
            guard asset.width == width, asset.height == height,
                  abs(asset.durationSeconds - Double(seconds)) < 0.01 else {
                throw BlenderFailure("Couldn’t verify the RealityKit movie.")
            }
            context.insert(asset)
            do { try context.save() }
            catch { context.delete(asset); throw error }
            return asset
        } catch {
            storage.deleteFile(at: path)
            if let thumbnail = asset.thumbnailFilePath { storage.deleteFile(at: thumbnail) }
            throw error
        }
    }
}

extension ImportedAsset {
    var realityFilm: RealityFilm? {
        guard let captureMetadata, let scene = try? JSONDecoder().decode(RealityFilm.self, from: captureMetadata),
              scene.valid else { return nil }
        return scene
    }
}

@MainActor
final class RealityFilmRenderer {
    private let scene: RealityFilm
    private let renderer: RealityRenderer
    private let output: RealityRenderer.CameraOutput
    private let texture: MTLTexture
    /// One closure per pass, each posing the scene for a fraction of the movie.
    private let animate: (Double) -> [() -> Void]
    private let queue: MTLCommandQueue
    private lazy var add = MPSImageAdd(device: texture.device)
    /// Running averages in linear light, allocated only for scenes that blur.
    private var averages: [MTLTexture] = []
    private let context: CIContext
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!

    private init(output scene: RealityFilm, configure: (RealityRenderer) throws -> (Double) -> [() -> Void]) throws {
        guard scene.valid, let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw BlenderFailure("RealityKit needs Metal and a supported movie size.")
        }
        self.scene = scene
        self.queue = queue
        context = CIContext(mtlDevice: device)
        renderer = try RealityRenderer()
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: scene.width, height: scene.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let target = device.makeTexture(descriptor: descriptor) else {
            throw BlenderFailure("Couldn’t allocate the RealityKit render target.")
        }
        texture = target
        output = try .init(.singleProjection(colorTexture: target))
        renderer.cameraSettings.colorBackground = .color(CGColor(srgbRed: 0.04, green: 0.06, blue: 0.13, alpha: 1))
        animate = try configure(renderer)
    }

    #if os(macOS)
    convenience init(design: BlenderDesign) throws {
        try design.validate()
        let scene = design.scene
        guard scene.first == 1, scene.step == 1, scene.fpsDenominator == 1,
              scene.frameCount.isMultiple(of: scene.fpsNumerator) else {
            throw BlenderFailure("Unsupported RealityKit frame range or frame rate.")
        }
        let output = RealityFilm(width: scene.width, height: scene.height, fps: scene.fpsNumerator,
                                 seconds: scene.frameCount / scene.fpsNumerator)
        try self.init(output: output) { renderer in
            let graph = try RealityFilmGraph(design: design, renderer: renderer)
            return { fraction in
                let sample = floor(min(1, max(0, fraction)) * Double(scene.frameCount) + 1e-9)
                let frame = min(scene.last, scene.first + Int(sample))
                let count = graph.sampleCount(at: frame)
                return (0..<count).map { index in { graph.apply(frame: frame, sample: index, of: count) } }
            }
        }
    }
    #endif

    convenience init(_ scene: RealityFilm) throws {
        try self.init(output: scene) { Self.preset(scene, renderer: $0) }
    }

    private static func preset(_ scene: RealityFilm, renderer: RealityRenderer) -> (Double) -> [() -> Void] {
        let subject = Entity()
        let camera = PerspectiveCamera()
        let angle = Float(scene.elevation) * .pi / 180
        let radius = Float(scene.distance) * max(1, Float(scene.height) / Float(scene.width))
        camera.camera.fieldOfViewInDegrees = 42
        camera.look(at: .zero, from: [0, radius * sin(angle), radius * cos(angle)], relativeTo: nil)
        renderer.entities.append(contentsOf: [camera, subject])
        renderer.activeCamera = camera
        for (position, intensity) in [(SIMD3<Float>(-3, 4, 3), Float(2400)), ([3, 2, -3], 1500)] {
            let light = DirectionalLight()
            light.light.intensity = intensity
            light.look(at: .zero, from: position, relativeTo: nil)
            renderer.entities.append(contentsOf: [light])
        }
        let material: SimpleMaterial = switch scene.finish {
        case .copper: .init(color: .systemOrange, roughness: 0.32, isMetallic: false)
        case .ocean: .init(color: .systemBlue, roughness: 0.32, isMetallic: false)
        case .jade: .init(color: .systemMint, roughness: 0.32, isMetallic: false)
        }
        let white = SimpleMaterial(color: .white, roughness: 0.25, isMetallic: false)
        func add(_ mesh: MeshResource, _ material: SimpleMaterial, at point: SIMD3<Float> = .zero) {
            let model = ModelEntity(mesh: mesh, materials: [material])
            model.position = point
            subject.addChild(model)
        }
        switch scene.subject {
        case .cube:
            add(.generateBox(size: 1.65, cornerRadius: 0.14), material)
        case .orbit:
            add(.generateSphere(radius: 0.74), material)
            for index in 0..<12 {
                let a = Float(index) * .pi / 6
                add(.generateSphere(radius: 0.07 + Float(index) * 0.012), white,
                    at: [1.42 * cos(a), 0.52 * sin(a), 1.25 * sin(a)])
            }
        case .pillars:
            for index in 0..<10 {
                let a = Float(index) * .pi / 5
                let h = 0.45 + Float(index) * 0.18
                add(.generateBox(size: [0.4, h, 0.4], cornerRadius: 0.06), index.isMultiple(of: 2) ? material : white,
                    at: [cos(a), h / 2 - 1, sin(a)])
            }
        }
        return { fraction in
            [{ subject.orientation = simd_quatf(angle: Float(0.55 + fraction * scene.turns * 2 * .pi), axis: [0, 1, 0]) }]
        }
    }

    private func frame(at fraction: Double) async throws -> CIImage {
        let passes = animate(fraction)
        var result = texture
        for (index, pose) in passes.enumerated() {
            try Task.checkCancellation()
            pose()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                do {
                    try renderer.updateAndRender(deltaTime: index == 0 ? 1 / Double(scene.fps) : 0, cameraOutput: output,
                        onComplete: { _ in continuation.resume() })
                } catch { continuation.resume(throwing: error) }
            }
            if passes.count > 1 { result = try await average(pass: index, of: passes.count) }
        }
        // Core Image must read a single pass and an average alike, or the exposure
        // would jump when the aperture or the shutter opens.
        guard let image = CIImage(mtlTexture: result, options: [.colorSpace: space]) else {
            throw BlenderFailure("Couldn’t read the RealityKit frame.")
        }
        return image.oriented(.downMirrored)
    }

    /// Add the rendered pass to the running average. Sampling the sRGB target
    /// returns linear light, so highlights spread as they would through a lens.
    private func average(pass: Int, of count: Int) async throws -> MTLTexture {
        if averages.isEmpty {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                width: scene.width, height: scene.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            averages = (0..<2).compactMap { _ in texture.device.makeTexture(descriptor: descriptor) }
        }
        guard averages.count == 2, let commands = queue.makeCommandBuffer() else {
            throw BlenderFailure("Couldn’t allocate the camera blur.")
        }
        let target = averages[pass % 2]
        add.primaryScale = 1 / Float(count)
        // The first pass replaces whatever the previous frame left behind.
        add.secondaryScale = pass == 0 ? 0 : 1
        add.encode(commandBuffer: commands, primaryTexture: texture,
                   secondaryTexture: pass == 0 ? texture : averages[1 - pass % 2], destinationTexture: target)
        commands.commit()
        await commands.completed()
        if let error = commands.error { throw error }
        return target
    }

    func preview(at fraction: Double) async throws -> CGImage? {
        let image = try await frame(at: fraction)
        return context.createCGImage(image, from: image.extent)
    }

    func write(to url: URL, preview: ((CGImage) -> Void)? = nil, progress: (Double) -> Void) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: scene.width, AVVideoHeightKey: scene.height
        ])
        guard writer.canAdd(input) else { throw BlenderFailure("Cannot encode this size with H.264.") }
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: scene.width, kCVPixelBufferHeightKey as String: scene.height,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let count = scene.seconds * scene.fps
        var nextPreview = ContinuousClock.now
        for index in 0..<count {
            try Task.checkCancellation()
            let image = try await frame(at: Double(index) / Double(count))
            while !input.isReadyForMoreMediaData && writer.status == .writing {
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == 0,
                  let buffer else { throw BlenderFailure("Couldn’t allocate a movie frame.") }
            context.render(image, to: buffer, bounds: image.extent, colorSpace: space)
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: Int32(scene.fps))) else {
                throw writer.error ?? BlenderFailure("Couldn’t encode a RealityKit frame.")
            }
            if let preview, ContinuousClock.now >= nextPreview || index == count - 1 {
                let scale = min(1, 640 / max(image.extent.width, image.extent.height))
                let small = image.transformed(by: .init(scaleX: scale, y: scale))
                if let frame = context.createCGImage(small, from: small.extent) { preview(frame) }
                nextPreview = .now + .milliseconds(400)
            }
            progress(Double(index + 1) / Double(count))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(scene.seconds), timescale: 1))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? BlenderFailure("Movie export failed.") }
    }
}
