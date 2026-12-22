import FilmCoreProtocol
import FilmMotionRuntime
import AVFoundation
import AppKit
import Foundation
import MotionCore
import MotionSwiftUI
import SkiaKit
import SwiftData
import Testing
import VideoEditorCore

@testable import film_workflow

@Suite(
    "Numbered Blender frames",
    .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Blender.app/Contents/MacOS/Blender"),
             "Requires a local Blender installation")
)
@MainActor
struct BlenderFrameMappingTests {
    private let executable = URL(fileURLWithPath: "/Applications/Blender.app/Contents/MacOS/Blender")

    /// Eight bars encode the Blender frame number. These survive ProRes and
    /// export compression without OCR, font or color-management dependencies.
    private func fixture(in root: URL) async throws -> URL {
        try await BlenderRenderService.launch(executable: executable, directory: root, python: #"""
        import bpy
        from pathlib import Path
        root = Path(__file__).parent
        bpy.ops.wm.read_factory_settings(use_empty=True)
        s = bpy.context.scene
        s.name = 'Numbered'
        s.render.engine = 'CYCLES'
        s.cycles.device = 'CPU'
        s.cycles.samples = 1
        s.cycles.use_denoising = False
        s.cycles.max_bounces = 0
        s.render.resolution_x, s.render.resolution_y = 128, 72
        s.render.resolution_percentage = 100
        s.render.fps, s.render.fps_base = 24, 1
        s.frame_start, s.frame_end = 1, 240
        s.view_settings.view_transform = "Standard"
        bpy.ops.object.camera_add(location=(0,0,5))
        s.camera = bpy.context.object
        s.camera.data.type = 'ORTHO'
        s.camera.data.ortho_scale = 8
        white = bpy.data.materials.new("White")
        white.use_nodes = True
        tree = white.node_tree
        tree.nodes.clear()
        light = tree.nodes.new("ShaderNodeEmission")
        output = tree.nodes.new("ShaderNodeOutputMaterial")
        tree.links.new(light.outputs["Emission"], output.inputs["Surface"])
        for bit in range(8):
            bpy.ops.mesh.primitive_plane_add(size=1,location=(bit-3.5,0,0))
            plane = bpy.context.object
            plane.name = f"Frame bit {bit}"
            plane.scale.y = 4
            plane.data.materials.append(white)
            for frame in range(1,241):
                plane.hide_render = frame & (1 << bit) == 0
                plane.keyframe_insert(data_path="hide_render",frame=frame)
        s.frame_set(1)
        bpy.ops.wm.save_as_mainfile(filepath=str(root/'Numbered.blend'))
        """#, request: [String: String]())
        return root.appendingPathComponent("Numbered.blend")
    }

    private func frameNumbers(_ url: URL, greenBackground: Bool = false) async throws -> [Int] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var frames: [Int] = []
        var greenVisible = true
        while let sample = try await provider.next() {
            #expect(sample.presentationTimeStamp == CMTime(value: Int64(frames.count), timescale: 24))
            guard let buffer = CMReadySampleBuffer<CVReadOnlyPixelBuffer>(sample)?.content else {
                throw BlenderFailure("Cannot read the numbered movie.")
            }
            let size = buffer.size
            let value = buffer.accessUnsafeRawPlaneBytes { planes in
                let row = planes[0].properties.bytesPerRow * (size.height / 2)
                var value = 0
                for bit in 0..<8 {
                    let x = (2 * bit + 1) * size.width / 16
                    let pixel = row + x * 4
                    if planes[0].bytes[pixel] > 128 { value |= 1 << bit }
                    else if planes[0].bytes[pixel + 1] < 180 { greenVisible = false }
                }
                return value
            }
            frames.append(value)
        }
        try #require(reader.status == .completed)
        if greenBackground { #expect(greenVisible) }
        return frames
    }

    private func checkPreview(_ sequence: SequenceProject, document: ProjectDocument, expected: [Int], greenBackground: Bool) async throws {
        try await document.session?.flush()
        let timeline = sequence.timeline
        let resolver = DocumentMediaResolver(document: document, width: timeline.width, height: timeline.height, fps: timeline.fps)
        let local = await MotionSequenceEngine.sources(for: timeline, document: document, resolver: resolver)
        let remote = try await document.previewInputs.snapshot(for: sequence.id, language: "", document: document)
        #expect(try remote.decodedTimeline() == timeline)
        let sourceID = try #require(timeline.renderedClips.first?.source.id)
        let localSource = try #require(local.manifest(for: timeline)[sourceID])
        let remoteSource = try #require(remote.sources[sourceID])
        #expect(remoteSource.frameDuration == localSource.frameDuration)
        #expect(remoteSource.frameDuration != nil)
        #expect(remoteSource.duration == localSource.duration)
        #expect(remoteSource.width == localSource.width)
        #expect(remoteSource.height == localSource.height)
        let compiled = try await remote.compilePreview()
        compiled.film.processor.register()
        let player = MotionPlayer(configuration: .init(scale: 1, backend: .gpu))
        defer {
            player.pause()
            compiled.film.processor.unregister()
        }
        await player.load(.bundle(compiled.bundle), compositionID: MotionSequenceComposition.compositionID)
        // Both trim boundaries and the two frames on either side of the split.
        let middle = expected.count / 2
        for index in [0, 1, 4, middle - 1, middle, expected.count - 1] {
            player.seek(to: index)
            let deadline = ContinuousClock.now + .seconds(5)
            while player.displayedFrame?.frame != index, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let frame = try #require(player.displayedFrame)
            try #require(frame.frame == index)
            let pixels = NSBitmapImageRep(cgImage: frame.image)
            var value = 0
            for bit in 0..<8 {
                let x = (2 * bit + 1) * pixels.pixelsWide / 16
                let color = try #require(pixels.colorAt(x: x, y: pixels.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                if color.redComponent > 0.5 { value |= 1 << bit }
                else if greenBackground { #expect(color.greenComponent > 0.7) }
            }
            #expect(value == expected[index])
        }
    }

    @Test("A cut using Blender frames 49–96 survives a shorter movie and rejects a missing frame")
    func numberedFrames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BlenderFrames-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await fixture(in: root)
        let original = try Data(contentsOf: source)
        let inspection = try await BlenderRenderService.inspect(executable: executable, source: source,
                                                                directory: root.appendingPathComponent("Inspect"))
        let document = try ProjectDocument.create(at: root.appendingPathComponent("Frames.rxfilmstudio"))
        let context = document.container.mainContext
        let asset = ImportedAsset(name: "Numbered", kind: .video, originalPath: source.path)
        try asset.linkBlenderSource(source)
        context.insert(asset)
        let fingerprint = try #require(BlenderFingerprint(source))
        var edits: [(SequenceProject, [Int])] = []
        #expect(asset.resolveURL() == nil)
        for end in [240, 120, 95] {
            var scene = inspection.active
            scene.last = end
            let directory = root.appendingPathComponent("Frames-\(end)")
            var link = try #require(asset.blenderLink)
            link.apply(inspection, fingerprint: fingerprint)
            link.override = scene
            link.transparent = end == 120
            try asset.setBlenderLink(link)
            let result = try await BlenderRenderService.render(executable: executable, source: source,
                                                               directory: directory, scene: scene, transparent: link.transparent) { _ in }
            let frames = try await frameNumbers(result.movieURL)
            try #require(frames == Array(1...end))
            let previous = asset.resolveURL()
            if end == 95 {
                #expect(throws: BlenderCompatibilityError.self) {
                    try BlenderPublication.publish(result, to: asset, job: UUID(), fingerprint: fingerprint,
                                                   expected: link, context: context)
                }
                #expect(asset.resolveURL() == previous)
                for (sequence, _) in edits { #expect(sequence.timeline.allClips.first?.sourceDuration == 5) }
                continue
            }
            try BlenderPublication.publish(result, to: asset, job: UUID(), fingerprint: fingerprint,
                                           expected: link, context: context)
            #expect(asset.resolveURL() != previous)
            if end == 240 {
                for rate in [1.0, 0.5, 2.0] {
                    for reversed in [false, true] {
                        let sequence = SequenceProject(name: "Frames 49–96 \(rate)x \(reversed ? "reverse" : "forward")")
                        context.insert(sequence)
                        let clip = Clip(source: asset.clipSource, start: 0, duration: 2 / rate, inPoint: 2,
                                        playbackRate: rate, isReversed: reversed, sourceDuration: asset.durationSeconds)
                        sequence.timeline = Timeline(width: 128, height: 72, fps: 24,
                                                     tracks: [Track(kind: .video, name: "V1", clips: [clip])],
                                                     backgroundHex: "#00ff00")
                        try TimelineEditor.split(&sequence.timeline, clipID: clip.id, at: 1 / rate)
                        let expected = (0..<Int(48 / rate)).map { frame in
                            let offset = Int(Double(frame) * rate)
                            return reversed ? 96 - offset : 49 + offset
                        }
                        edits.append((sequence, expected))
                    }
                }
                try context.save()
            }
            for (sequence, expected) in edits {
                try await checkPreview(sequence, document: document, expected: expected, greenBackground: link.transparent)
                let output = try await SequenceRenderService.render(sequence: sequence, document: document,
                                                                     options: .init(video: .h264, audio: nil),
                                                                     destination: .folder(root)) { _ in }
                let exported = try await frameNumbers(output.url, greenBackground: link.transparent)
                #expect(exported == expected, "\(sequence.name), end \(end)")
            }
        }
        #expect(try Data(contentsOf: source) == original)
        await document.close()
    }
}
