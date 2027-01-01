import CoreImage
import Foundation

/// The desk measures from the top left. Core Image measures from the bottom
/// left. Apply the input crop before scaling it into its placement.
nonisolated enum BroadcastCompositor {
    static let canvas = CGRect(x: 0, y: 0, width: BroadcastFrame.width, height: BroadcastFrame.height)
    static let black = CIImage(color: .black).cropped(to: canvas)

    static func rect(_ unit: CGRect, in bounds: CGRect) -> CGRect {
        CGRect(x: bounds.minX + unit.minX * bounds.width, y: bounds.minY + (1 - unit.maxY) * bounds.height,
               width: unit.width * bounds.width, height: unit.height * bounds.height)
    }

    static func placement(_ source: BroadcastSource, elapsed: Double) -> CGRect {
        let a = source.frame
        guard let b = source.endFrame else { return a }
        let progress = max(0, min(1, elapsed / max(0.01, source.movementDuration)))
        return CGRect(x: a.minX + (b.minX - a.minX) * progress, y: a.minY + (b.minY - a.minY) * progress,
                      width: a.width + (b.width - a.width) * progress, height: a.height + (b.height - a.height) * progress)
    }

    static func layer(_ image: CIImage, source: BroadcastSource, elapsed: Double, movement: Double, exiting: Double?) -> CIImage? {
        var crop = rect(source.crop, in: image.extent)
        var target = rect(placement(source, elapsed: movement), in: canvas)
        guard crop.width > 0, crop.height > 0, target.width > 0, target.height > 0 else { return nil }
        if source.preserveAspectRatio == true {
            let scale = max(target.width / crop.width, target.height / crop.height)
            let size = CGSize(width: target.width / scale, height: target.height / scale)
            crop = CGRect(x: crop.midX - size.width / 2, y: crop.midY - size.height / 2,
                          width: size.width, height: size.height)
        }
        let duration = max(0.01, source.transitionDuration)
        let entering = min(1, elapsed / duration)
        let leaving = min(1, (exiting ?? 0) / duration)
        var opacity = source.layerOpacity
        if source.entry == .fade { opacity *= entering }
        if source.exit == .fade { opacity *= 1 - leaving }
        if source.entry == .slide { target.origin.x -= target.maxX * (1 - entering) }
        if source.exit == .slide { target.origin.x -= target.maxX * leaving }
        guard opacity > 0 else { return nil }
        // Core Image's y axis points up. The editor measures clockwise from the top.
        let transform = CGAffineTransform(translationX: target.midX, y: target.midY)
            .rotated(by: -source.angle * .pi / 180)
            .scaledBy(x: target.width / crop.width, y: target.height / crop.height)
            .translatedBy(x: -crop.midX, y: -crop.midY)
        guard crop.applying(transform).intersects(canvas) else { return nil }
        let layer = image.cropped(to: crop).transformed(by: transform)
        if opacity == 1 { return layer }
        return layer.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity)])
    }
}

/// State belongs to one monitor. A graphic can finish animating in Preview
/// while its first program frame is still waiting for the operator's Take.
nonisolated final class BroadcastPicture {
    typealias Inputs = [BroadcastInputKey: BroadcastInput]

    private final class Layer {
        var source: BroadcastSource
        let input: BroadcastInput
        var playhead: BroadcastPlayhead?
        var stage: BroadcastStage?
        var started: Double
        var begun: Bool
        var movementStarted: Double
        var exiting: Double?

        init(source: BroadcastSource, input: BroadcastInput, time: Double) {
            self.input = input
            self.source = source
            started = time
            movementStarted = time
            stage = input.motion?.stage(live: input.live)
            begun = stage == nil
            if let movie = input.movie {
                playhead = BroadcastPlayhead(movie) { [weak input] message in input?.fail(message) }
            }
        }

        func image(at time: Double) -> CIImage? {
            if !begun {
                // The entrance starts with the first drawn frame, not while it is drawn.
                guard stage?.isReady == true else { return nil }
                begun = true
                started = time
                movementStarted = time
            }
            let elapsed = time - started
            guard input.problem == nil else { return nil }
            let picture = if let stage {
                stage.image(at: elapsed, live: input.live, looping: source.loops == true)
            } else {
                playhead?.image(at: elapsed, looping: source.kind == .video) ?? input.samples.image(at: time)
            }
            guard let image = picture else { return nil }
            return BroadcastCompositor.layer(image, source: source, elapsed: elapsed,
                                             movement: time - movementStarted, exiting: exiting.map { time - $0 })
        }
    }

    private var layers: [Layer] = []

    func compose(_ scene: BroadcastScene, inputs: Inputs, time: Double) -> CIImage {
        let active = scene.sources.filter { $0.isVisible && !$0.kind.isAudio }
        var next: [Layer] = []
        for source in active {
            guard let input = inputs[BroadcastInputKey(source)], input.isReady(at: time) else { continue }
            if let layer = layers.first(where: { $0.source.id == source.id && $0.input === input && $0.exiting == nil }) {
                if source.frame != layer.source.frame || source.endFrame != layer.source.endFrame
                    || source.movementDuration != layer.source.movementDuration {
                    // Changing the path of a playing video must not rewind
                    // the file or restart its entry transition.
                    layer.movementStarted = time
                }
                layer.source = source
                next.append(layer)
            } else {
                next.append(Layer(source: source, input: input, time: time))
            }
        }
        for (index, layer) in layers.enumerated() where layer.source.exit != .none {
            guard !active.contains(where: { $0.id == layer.source.id }) else { continue }
            let start = layer.exiting ?? time
            if time - start < layer.source.transitionDuration {
                layer.exiting = start
                next.insert(layer, at: min(index, next.count))
            }
        }
        layers = next
        var image = BroadcastCompositor.black
        for layer in layers {
            if let overlay = layer.image(at: time) { image = overlay.composited(over: image) }
        }
        return image.cropped(to: BroadcastCompositor.canvas)
    }
}
