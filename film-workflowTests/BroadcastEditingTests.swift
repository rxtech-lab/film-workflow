import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import RxAgentSDK
import SwiftUI
import Testing
@testable import film_workflow

/// Resizing on the canvas, the mixer, and graphics that appear while they are written.
struct BroadcastEditingTests {
    private let canvas = CGSize(width: 640, height: 360)
    private let frame = CGRect(x: 0.25, y: 0.25, width: 0.4, height: 0.3)

    private func ratio(_ rect: CGRect) -> CGFloat { rect.width * canvas.width / (rect.height * canvas.height) }
    private func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.000_1 }

    @Test(arguments: [0.0, 30, -75]) func cornersKeepProportionsAndTheOppositeCorner(angle: Double) {
        func corner(_ rect: CGRect, _ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let offset = CGPoint(x: x * rect.width * canvas.width / 2, y: y * rect.height * canvas.height / 2)
                .applying(CGAffineTransform(rotationAngle: angle * .pi / 180))
            return CGPoint(x: rect.midX * canvas.width + offset.x, y: rect.midY * canvas.height + offset.y)
        }
        for handle in BroadcastHandle.allCases where handle.isCorner {
            for drag in [CGSize(width: 24, height: -7), CGSize(width: -30, height: 12)] {
                let resized = BroadcastPlacement.resize(frame, angle: angle, from: handle, by: drag, in: canvas)
                #expect(resized != frame && close(ratio(resized), ratio(frame)))
                let before = corner(frame, -handle.x, -handle.y), after = corner(resized, -handle.x, -handle.y)
                #expect(hypot(before.x - after.x, before.y - after.y) < 0.01)
            }
        }
    }

    @Test func edgesChangeOneSideOnly() {
        let wide = BroadcastPlacement.resize(frame, angle: 0, from: .right, by: CGSize(width: 64, height: 90), in: canvas)
        #expect(close(wide.width, 0.5) && close(wide.height, 0.3) && close(wide.minX, 0.25) && close(wide.minY, 0.25))
        let tall = BroadcastPlacement.resize(frame, angle: 0, from: .top, by: CGSize(width: 64, height: -36), in: canvas)
        #expect(close(tall.height, 0.4) && close(tall.width, 0.4) && close(tall.maxY, 0.55))
    }

    @Test func resizingReachesPastTheCanvas() {
        for handle in BroadcastHandle.allCases {
            for drag in [CGSize(width: 5000, height: 5000), CGSize(width: -5000, height: -5000)] {
                let resized = BroadcastPlacement.resize(frame, angle: 0, from: handle, by: drag, in: canvas)
                #expect(resized == BroadcastSource.placed(resized))
                if handle.isCorner { #expect(close(ratio(resized), ratio(frame))) }
            }
        }
        // The fixed side stays put while the other one leaves the canvas, and sticks to the edge nearby.
        let past = BroadcastPlacement.resize(frame, angle: 0, from: .right, by: CGSize(width: 320, height: 0), in: canvas)
        #expect(close(past.minX, 0.25) && close(past.maxX, 1.15))
        let flush = BroadcastPlacement.resize(frame, angle: 0, from: .right, by: CGSize(width: 228, height: 0), in: canvas)
        #expect(close(flush.minX, 0.25) && close(flush.maxX, 1))
        // A full-screen camera can be made smaller from any corner.
        let inset = BroadcastPlacement.resize(BroadcastSource.full, angle: 0, from: .topLeft, by: CGSize(width: 320, height: 180), in: canvas)
        #expect(close(inset.width, 0.5) && close(inset.height, 0.5) && close(inset.maxX, 1) && close(inset.maxY, 1))
        // A square picture in a wide space is centered in it.
        let square = BroadcastPlacement.fit(CGSize(width: 100, height: 100), in: BroadcastSource.full, canvas: canvas)
        #expect(close(square.height, 1) && close(ratio(square), 1) && close(square.midX, 0.5))
    }

    @Test func layersMoveOffTheCanvas() throws {
        func move(_ rect: CGRect, _ x: CGFloat, _ y: CGFloat, angle: Double = 0) -> CGRect {
            BroadcastPlacement.move(rect, angle: angle, by: CGSize(width: x, height: y), in: canvas)
        }
        let camera = move(BroadcastSource.full, -160, 90)
        #expect(camera == CGRect(x: -0.25, y: 0.25, width: 1, height: 1))
        #expect(!move(frame, 640, 0).intersects(BroadcastSource.full) && !move(frame, 0, -360).intersects(BroadcastSource.full))
        // Near an edge it lines up exactly, unless it is rotated.
        #expect(move(BroadcastSource.full, 4, -5) == BroadcastSource.full)
        #expect(move(frame, -157, 0).minX == 0 && close(move(frame, 221, 0).maxX, 1))
        #expect(close(move(frame, -157, 0, angle: 20).minX, 0.25 - 157 / 640))
        #expect(BroadcastPlacement.centered(camera) == BroadcastSource.full)

        // Only what is inside the frame is drawn.
        var layer = BroadcastSource(name: "Camera", kind: .camera, locator: "1", frame: camera)
        let picture = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        func drawn(_ layer: BroadcastSource) -> CGRect? {
            BroadcastCompositor.layer(picture, source: layer, elapsed: 1, movement: 1, exiting: nil)?.extent.intersection(BroadcastCompositor.canvas)
        }
        let visible = try #require(drawn(layer))
        #expect(abs(visible.maxX - 960) < 1 && abs(visible.maxY - 540) < 1 && visible.minX == 0 && visible.minY == 0)
        layer.frame.origin.x = -1.5
        #expect(drawn(layer) == nil)
    }

    @Test func theSelectedLayerIsTheOneThatMoves() {
        let camera = BroadcastSource(name: "Camera", kind: .camera, locator: "1")
        let code = BroadcastSource(name: "QR code", kind: .motion, locator: "2")
        let results = BroadcastSource(name: "Results", kind: .motion, locator: "3")
        let title = BroadcastSource(name: "Title", kind: .motion, locator: "4", frame: frame)
        let layers = [camera, code, title, results]
        let inside = CGPoint(x: 200, y: 120), outside = CGPoint(x: 20, y: 20)
        for layer in [camera, code, results] {
            #expect(BroadcastPlacement.grab(outside, selected: layer, layers, in: canvas)?.id == layer.id)
            #expect(BroadcastPlacement.grab(inside, selected: layer, layers, in: canvas)?.id == title.id)
        }
        #expect(BroadcastPlacement.grab(outside, selected: nil, layers, in: canvas)?.id == results.id)
        #expect(BroadcastPlacement.grab(outside, selected: title, layers, in: canvas)?.id == results.id)
    }

    @MainActor @Test func layersOutsideTheFrameAreSaved() async throws {
        try await withDesk { desk in
            var camera = BroadcastSource(name: "Camera", kind: .camera, locator: "none")
            camera.frame = CGRect(x: -0.4, y: 0.3, width: 1.5, height: 1.5)
            camera.endFrame = CGRect(x: 1.2, y: -2, width: 0.5, height: 0.5)
            desk.editScene { $0.sources = [camera] }
            desk.save()
            let package = desk.document.storage.packageURL
            let saved = try BroadcastShow.load(from: package)
            #expect(saved.scenes[0].sources == [camera])
            // A crop still has to stay inside its picture.
            camera.crop = CGRect(x: -0.1, y: 0, width: 1, height: 1)
            desk.editScene { $0.sources = [camera] }
            desk.save()
            #expect(throws: CocoaError.self) { try BroadcastShow.load(from: package) }
        }
    }

    @Test func clicksReachAnInsetBelowFullScreenArtwork() {
        let game = BroadcastSource(name: "Game", kind: .window, locator: "1")
        var camera = BroadcastSource(name: "Camera", kind: .camera, locator: "2")
        camera.frame = CGRect(x: 0.7, y: 0.7, width: 0.25, height: 0.25)
        let artwork = BroadcastSource(name: "Art", kind: .motion, locator: "3")
        let layers = [game, camera, artwork, BroadcastSource(name: "Mic", kind: .microphone, locator: "4")]
        #expect(BroadcastPlacement.hit(CGPoint(x: 500, y: 300), layers, in: canvas)?.id == camera.id)
        #expect(BroadcastPlacement.hit(CGPoint(x: 100, y: 100), layers, in: canvas)?.id == artwork.id)
    }

    /// Real mouse events on the canvas, for a camera and an image of the scene.
    @MainActor @Test func draggingOnTheCanvas() async throws {
        try await withDesk { desk in
            var camera = BroadcastSource(name: "Camera", kind: .camera, locator: "none")
            camera.frame = CGRect(x: 0.5, y: 0.5, width: 0.25, height: 0.25)
            let game = BroadcastSource(name: "Game", kind: .image, locator: "none.png")
            desk.editScene { $0.sources = [game, camera] }
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: canvas), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: PlacementCanvas(desk: desk).frame(width: canvas.width, height: canvas.height))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(200))
            @MainActor func send(_ type: NSEvent.EventType, _ point: CGPoint) async throws {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: point.x, y: canvas.height - point.y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(30))
            }
            @MainActor func drag(_ start: CGPoint, by offset: CGSize) async throws {
                try await send(.leftMouseDown, start)
                for step in 1...4 {
                    let part = CGFloat(step) / 4
                    try await send(.leftMouseDragged, CGPoint(x: start.x + offset.width * part, y: start.y + offset.height * part))
                }
                try await send(.leftMouseUp, CGPoint(x: start.x + offset.width, y: start.y + offset.height))
                try await Task.sleep(for: .milliseconds(100))
            }
            @MainActor func placed() -> BroadcastSource { desk.edited.sources[1] }
            // A click selects the inset, not the game behind it.
            try await send(.leftMouseDown, CGPoint(x: 400, y: 225))
            try await send(.leftMouseUp, CGPoint(x: 400, y: 225))
            try await Task.sleep(for: .milliseconds(100))
            #expect(desk.selectedSource == camera.id)
            // Its top left corner is at 320 × 180.
            try await drag(CGPoint(x: 320, y: 180), by: CGSize(width: -80, height: -20))
            let scaled = placed().frame
            #expect(scaled.width > 0.27 && close(ratio(scaled), 16 / 9) && close(scaled.maxX, 0.75) && close(scaled.maxY, 0.75), "\(scaled)")
            // The right edge stretches it, and the camera is cropped instead of distorted.
            try await drag(CGPoint(x: 480, y: scaled.midY * canvas.height), by: CGSize(width: 64, height: 40))
            let stretched = placed()
            #expect(close(stretched.frame.width, scaled.width + 0.1) && close(stretched.frame.height, scaled.height), "\(stretched.frame)")
            #expect(stretched.preserveAspectRatio == true)
            try await drag(CGPoint(x: stretched.frame.midX * canvas.width, y: stretched.frame.midY * canvas.height), by: CGSize(width: -64, height: -36))
            #expect(close(placed().frame.minX, stretched.frame.minX - 0.1) && close(placed().frame.minY, stretched.frame.minY - 0.1))
            #expect(desk.edited.sources[0] == game && desk.show.lastCut == nil)
            // It leaves the frame on the right, and its outline doesn't keep the full-screen game from moving too.
            let inset = placed().frame
            try await drag(CGPoint(x: inset.midX * canvas.width, y: inset.midY * canvas.height), by: CGSize(width: 300, height: 0))
            #expect(close(placed().frame.minX, inset.minX + 300 / 640) && placed().frame.maxX > 1.05, "\(placed().frame)")
            try await drag(CGPoint(x: 100, y: 300), by: CGSize(width: -64, height: -72))
            #expect(desk.selectedSource == game.id)
            let pushed = desk.edited.sources[0].frame
            #expect(close(pushed.minX, -0.1) && close(pushed.minY, -0.2) && pushed.size == BroadcastSource.full.size, "\(pushed)")
            // The corner that is still inside keeps resizing it.
            try await drag(CGPoint(x: pushed.maxX * canvas.width, y: pushed.maxY * canvas.height), by: CGSize(width: -128, height: -72))
            let smaller = desk.edited.sources[0].frame
            #expect(close(smaller.minX, -0.1) && close(smaller.minY, -0.2) && smaller.width < 0.85, "\(smaller)")
        }
    }

    // MARK: - Sound

    @Test func fadersAndMetersReadInDecibels() {
        #expect(BroadcastGain.volume(BroadcastGain.unity + 0.005) == 1)
        #expect(BroadcastGain.volume(0) == 0 && BroadcastGain.volume(1) == 2)
        for volume in [0.1, 0.5, 1, 1.7] { #expect(abs(BroadcastGain.volume(BroadcastGain.position(volume)) - volume) < 0.001) }
        #expect(BroadcastGain.label(1).hasPrefix("0") && BroadcastGain.label(2).hasPrefix("+6") && BroadcastGain.label(0).hasPrefix("−∞"))
        var meter = BroadcastMeter()
        meter.advance(to: 0.5, after: 0)
        #expect(abs(meter.level + 6.02) < 0.01)
        meter.advance(to: 0, after: 0.5)
        #expect(meter.level < -18 && abs(meter.peak + 6.02) < 0.01)
        for _ in 0..<200 { meter.advance(to: 0, after: 0.1) }
        #expect(meter == BroadcastMeter())
    }

    @Test func peaksCoverExactlyOneFrame() throws {
        let samples = BroadcastSamples()
        let block = try #require(AVAudioPCMBuffer(pcmFormat: BroadcastFrame.format, frameCapacity: AVAudioFrameCount(BroadcastFrame.samples)))
        block.frameLength = block.frameCapacity
        for channel in 0..<2 { block.floatChannelData?[channel].initialize(repeating: 0, count: BroadcastFrame.samples) }
        block.floatChannelData?[1][7] = -0.75
        samples.append(block, at: 1)
        #expect(samples.peak(tick: 30) == 0.75 && samples.peak(tick: 29) == 0 && samples.peak(tick: 31) == 0)
        let mix = BroadcastSamples.mix(tick: 30, tracks: [(samples, 0.5)])
        #expect(BroadcastSamples.peak(mix, channel: 0) == 0 && BroadcastSamples.peak(mix, channel: 1) == 0.375)
    }

    @MainActor @Test func aFaderReachesProgramWithoutATake() async throws {
        try await withDesk { desk in
            var mic = BroadcastSource(name: "Host", kind: .microphone, locator: "none")
            let picture = BroadcastSource(name: "Card", kind: .image, locator: "card.png")
            desk.editScene { $0.sources = [picture, mic] }
            desk.show.lastCut = desk.edited
            desk.setAudio(mic.id, volume: 0.5)
            desk.setAudio(mic.id, muted: true)
            mic.volume = 0.5
            mic.isVisible = false
            #expect(desk.edited.sources == [picture, mic] && desk.show.lastCut?.sources == [picture, mic])
            // A picture with the same request is left alone, and moves still wait for Take.
            desk.setAudio(picture.id, muted: true)
            var moved = picture
            moved.frame = frame
            desk.setLayer(moved)
            #expect(desk.edited.sources[0] == moved && desk.show.lastCut?.sources[0] == picture)
            // The sound of the program stays within reach from another scene.
            desk.addScene(BroadcastScene(name: "Break"))
            #expect(desk.audioChannels == [.init(source: mic, onProgram: true)])
        }
    }

    // MARK: - Sketches

    static let drawing = """
        Here is the graphic.
        ```tsx
        import React from "react";
        import { AbsoluteFill, useCurrentFrame, interpolate } from "remotion";
        export const COMPOSITION_DURATION_IN_FRAMES = 60;
        const teams = ["RED", "BLUE", "GOLD"]; // it's a list <of> names
        export const MyComposition: React.FC = () => {
          const frame = useCurrentFrame();
          const wide = frame < 90 ? 520 : 500;
          return (
            <AbsoluteFill>
              <div style={{ position: "absolute", left: 60, top: 60, width: wide, height: 120, background: "#ff0000" }} />
              <Badge label={`Round ${teams.length > 2 ? "A" : "B"}`} />
              {teams.map((team, i) => {
                const y = 240 + i * 130;
                return (
                  <div key={team} style={{ position: "absolute", left: 60, top: y, width: interpolate(frame, [0, 10], [300, 600], { extrapolateRight: "clamp" }), height: 100, background: "#0000ff" }}>
                    <span style={{ color: "white", fontSize: 48 }}>{team}</span>
                  </div>
                );
              })}
              {teams.length > 1 ? <div style={{ position: "absolute", right: 60, top: 60, width: 200, height: 200, background: "#00ff00" }}>Go &amp; win</div> : null}
            </AbsoluteFill>
          );
        };
        function Badge({ label }: { label: string }) {
          return <div style={{ position: "absolute", left: 700, top: 60, width: 160, height: 60, background: "#ffff00" }}>{label}</div>;
        }
        ```
        """

    @Test func everyDraftOfAGraphicCompiles() async throws {
        let answer = Self.drawing
        #expect(BroadcastSketchSource.drafts(of: "Thinking about it").isEmpty)
        #expect(BroadcastSketchSource.drafts(of: String(answer.prefix(300))).isEmpty)
        var newest = Set<String>()
        for length in stride(from: 0, through: answer.count, by: 9) {
            let drafts = BroadcastSketchSource.drafts(of: String(answer.prefix(length)))
            #expect(drafts.count <= 3)
            if let draft = drafts.first { newest.insert(draft.source) }
        }
        #expect(newest.count > 12, "\(newest.count) drafts")
        var failures: [String] = []
        await withTaskGroup(of: String?.self) { group in
            for source in newest {
                group.addTask {
                    do { _ = try await DirectorComposition.read(source); return nil }
                    catch { return "\(error.localizedDescription)\n\(source.suffix(220))" }
                }
            }
            for await failure in group { if let failure { failures.append(failure) } }
        }
        #expect(failures.isEmpty, "\(failures.count) of \(newest.count):\n\(failures.first ?? "")")
    }

    @MainActor @Test func aGraphicGrowsInPreviewAndNeverReachesProgram() async throws {
        let client = SlowClient(Self.drawing)
        try await withDesk(agent: DirectorAgent(client: client)) { desk in
            desk.start()
            let sent = Task { try await desk.draw("Teams", style: .remotion(brief: "Three teams")) { _ in } }
            /// Red bar, second team and green card, at canvas coordinates.
            let spots = [CGPoint(x: 100, y: 100), CGPoint(x: 100, y: 440), CGPoint(x: 1100, y: 200)]
            var stages: [[Bool]] = []
            for _ in 0..<400 where desk.sketch != nil || stages.isEmpty {
                try await Task.sleep(for: .milliseconds(25))
                guard desk.sketch?.isVisible == true, let image = desk.editImage else { continue }
                let seen = spots.map { Self.pixel(image, $0).prefix(3).contains { $0 > 120 } }
                if stages.last != seen { stages.append(seen) }
                #expect(desk.programImage.map { program in spots.allSatisfy { Self.pixel(program, $0).prefix(3).allSatisfy { $0 < 10 } } } != false)
                #expect(desk.preview.sources.isEmpty && !desk.canTake)
            }
            let graphic = try await sent.value
            #expect(graphic.kind == .motion)
            // Elements joined one after another, before the answer was complete.
            #expect(stages.contains([true, false, false]) && stages.contains([true, true, false]), "\(stages)")
            for _ in 0..<80 where desk.sketch != nil { try await Task.sleep(for: .milliseconds(50)) }
            #expect(desk.sketch == nil)
        }
    }

    @MainActor @Test func aCanceledGraphicLeavesPreview() async throws {
        try await withDesk(agent: DirectorAgent(client: SlowClient(Self.drawing))) { desk in
            desk.start()
            let sent = Task { try await desk.draw("Teams", style: .remotion(brief: "Three teams")) { _ in } }
            for _ in 0..<200 where desk.sketch?.isVisible != true { try await Task.sleep(for: .milliseconds(25)) }
            #expect(desk.sketch?.isVisible == true)
            sent.cancel()
            _ = await sent.result
            #expect(desk.sketch == nil && desk.show.staged.isEmpty)
        }
    }

    /// The sketch covers for the graphic it changes, in the same place.
    @MainActor @Test func aChangeIsDrawnWhereTheGraphicIs() async throws {
        try await withDesk(agent: DirectorAgent(client: SlowClient(Self.drawing))) { desk in
            var title = try await BroadcastGraphics.prepare("Maya", animated: false, in: desk.document)
            title.frame = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
            title.usesCanvasPlacement = true
            title.entry = .none
            desk.stage(title, select: true)
            desk.start()
            for _ in 0..<200 where !desk.canTake { try await Task.sleep(for: .milliseconds(25)) }
            desk.take()
            let program = desk.program
            let sent = Task { try await desk.redraw("Maya", change: "Show three teams") { _ in } }
            var drawn = false
            for _ in 0..<300 where !drawn {
                try await Task.sleep(for: .milliseconds(25))
                guard desk.sketch?.isVisible == true, let image = desk.editImage else { continue }
                // The red bar of the 960 × 240 file, inside the lower right quarter.
                let color = Self.pixel(image, CGPoint(x: 640 + 100 * 640 / 960, y: 360 + 100 * 360 / 240))
                drawn = color[0] > 200 && color[1] < 60 && color[2] < 60
            }
            #expect(drawn && desk.program == program)
            sent.cancel()
            _ = await sent.result
            #expect(desk.sketch == nil && desk.preview.sources.map(\.id) == [title.id])
        }
    }

    private static let context = CIContext()

    private static func pixel(_ image: CGImage, _ point: CGPoint) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(CIImage(cgImage: image), toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: point.x, y: CGFloat(image.height) - 1 - point.y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return pixel
    }

    @MainActor private func withDesk(agent: DirectorAgent? = nil, _ work: (BroadcastDesk) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try ProjectDocument.create(at: folder.appendingPathComponent("Show.flowcycut"), mode: .streaming)
        let desk = BroadcastDesk(document: document, agent: agent ?? DirectorAgent(client: SlowClient("")))
        try await work(desk)
        await desk.close()
        await document.close()
    }
}

/// Writes at about the pace of a fast model.
nonisolated final class SlowClient: AgentClient, @unchecked Sendable {
    let id: AgentClientID = "slow"
    let displayName = "Slow"
    let provider = AgentProvider.claudeCode
    let capabilities = AgentCapabilities.claudeCodeDefaults
    private let reply: String
    private let pause: Duration

    init(_ reply: String, pause: Duration = .milliseconds(30)) {
        self.reply = reply
        self.pause = pause
    }

    func isAvailable() async -> Bool { true }
    func availableModels() async -> [RxAgentSDK.AgentModelOption] { [] }
    func availableReasoningLevels() async -> [AgentReasoningOption] { [] }
    func cancel(turn: UUID) async {}
    func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task {
                var rest = reply[...]
                while !rest.isEmpty {
                    try await Task.sleep(for: pause)
                    continuation.yield(.textDelta(String(rest.prefix(14))))
                    rest = rest.dropFirst(14)
                }
                continuation.yield(.turnEnded(TurnResult()))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
