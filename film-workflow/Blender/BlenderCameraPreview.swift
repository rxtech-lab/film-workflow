import AVFoundation
import Observation

struct BlenderCameraFrame: Equatable {
    let url: URL
    let time: CMTime
}

extension BlenderEditorSession {
    /// The editor works on the source language. A library language selection
    /// must never substitute another translation for the text being edited.
    var currentRender: (url: URL, scene: BlenderScene)? {
        if let realityRevision {
            guard !isDirty, let url = realityMovie(for: realityRevision),
                  FileManager.default.isReadableFile(atPath: url.path) else { return nil }
            return (url, design.scene)
        }
        guard !isDirty, let sourceFingerprint, let link = asset.blenderLink,
              link.selected == design.scene.name, !link.needsRender, !link.incompatible,
              let movie = link.movie, movie.fingerprint == sourceFingerprint,
              movie.scene.name == design.scene.name, (try? movie.scene.validate()) != nil,
              movie.timing == BlenderTiming(movie.scene, frameCount: movie.scene.frameCount),
              movie.relativePath == asset.relativePath,
              BlenderFingerprint(asset.blenderSourceURL()) == sourceFingerprint,
              let url = asset.blenderMovieURL(movie) else { return nil }
        return (url, movie.scene)
    }

    var cameraFrame: BlenderCameraFrame? {
        guard cameraView, let render = currentRender else { return nil }
        let scene = render.scene
        guard (scene.first...scene.last).contains(previewFrame) else { return nil }
        // Each encoded sample holds until the next render step.
        let index = (previewFrame - scene.first) / scene.step
        return BlenderCameraFrame(url: render.url, time: scene.presentationTime(sample: index))
    }

    var cameraScene: BlenderScene {
        if cameraView, let scene = asset.blenderLink?.override, scene.name == design.scene.name,
           (try? scene.validate()) != nil { return scene }
        return design.scene
    }
}

/// Keep one decoder per movie and coalesce fast skims to the most recent
/// request. The timeline thumbnail cache rounds to tenths of a second.
@MainActor @Observable
final class BlenderCameraPreview {
    private(set) var displayed: (frame: BlenderCameraFrame, image: CGImage)?
    @ObservationIgnored private var generator: AVAssetImageGenerator?
    @ObservationIgnored private var requested: BlenderCameraFrame?
    @ObservationIgnored private var decoding = false

    /// Hold the last render across skims and seeks, even before the viewer's
    /// onChange starts decoding. Never cover an edit or a different movie.
    func image(for frame: BlenderCameraFrame?) -> CGImage? {
        guard let displayed, displayed.frame.url == frame?.url else { return nil }
        return displayed.image
    }

    func show(_ frame: BlenderCameraFrame?) {
        if requested?.url != frame?.url {
            generator?.cancelAllCGImageGeneration()
            generator = nil
            displayed = nil
            decoding = false
        }
        requested = frame
        guard let frame, !decoding, displayed?.frame != frame else { return }
        let decoder = generator ?? AVAssetImageGenerator(asset: AVURLAsset(url: frame.url))
        if generator == nil {
            decoder.requestedTimeToleranceBefore = .zero
            decoder.requestedTimeToleranceAfter = .zero
            decoder.maximumSize = CGSize(width: 2560, height: 2560)
            generator = decoder
        }
        decoding = true
        Task {
            var next = frame
            while true {
                let result = try? await decoder.image(at: next.time)
                guard generator === decoder, let requested else { return }
                // The pointer may have returned to the frame already on screen.
                if displayed?.frame == requested { break }
                if let result, result.actualTime == next.time {
                    displayed = (next, result.image)
                } else if requested == next {
                    displayed = nil
                }
                if requested == next { break }
                next = requested
            }
            decoding = false
        }
    }
}
