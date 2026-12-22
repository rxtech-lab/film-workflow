@preconcurrency import AVFoundation
import CoreImage
import Foundation
import Testing
@testable import film_workflow

@Suite("Broadcast desk", .serialized)
@MainActor
struct BroadcastDeskTests {
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(condition())
    }

    @Test("Preview edits, director staging and saved program are independent")
    func programAndStaging() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let project = try ProjectDocument.create(at: url, mode: .streaming)
        let desk = BroadcastDesk(document: project)
        project.broadcastDesk = desk
        let source = try await BroadcastGraphics.prepare("Gameplay", animated: false, in: project)
        let graphic = try await BroadcastGraphics.prepare("Maya", animated: false, in: project)
        desk.putSource(source)
        #expect(!desk.canStart)
        desk.start()
        try await eventually { desk.ready(desk.edited) && desk.editImage != nil }
        desk.take()
        #expect(desk.canStart)
        let original = desk.program
        var edit = source
        edit.crop = CGRect(x: 0.1, y: 0.1, width: 0.75, height: 0.8)
        edit.endFrame = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        desk.setLayer(edit)
        #expect(desk.program == original)
        #expect(desk.edited.sources == [edit])
        desk.stage(graphic, select: true)
        try await eventually { desk.issues[graphic.id] == nil }
        #expect(desk.liveOverlay == nil)
        desk.director.resume()
        desk.director.set(.create, true)
        desk.hear("Create scene Highlights")
        #expect(desk.show.scenes.count == 2)
        #expect(desk.program == original)
        desk.director.set(.change, true)
        desk.update()
        desk.hear("Switch to Highlights")
        #expect(desk.program.name == "Highlights")
        #expect(desk.liveOverlay == nil)
        #expect(desk.show.staged.count == 1)
        desk.director.set(.show, true)
        desk.show.overlayArea = CGRect(x: 0.3, y: 0.3, width: 0.35, height: 0.2)
        desk.hear("Show overlay Maya.")
        #expect(desk.liveOverlay?.frame == desk.show.overlayArea)
        #expect(desk.liveOverlay?.id == graphic.id)
        desk.show.output.destination = .custom
        desk.show.output.customURL = "rtmps://example.invalid/show"
        let saved = desk.show
        await project.close()
        let reopened = try ProjectDocument.open(url)
        let fresh = BroadcastDesk(document: reopened)
        #expect(fresh.loadFailure == nil)
        #expect(fresh.show == saved)
        #expect(!fresh.running && !fresh.outputs.isActive && fresh.liveOverlay == nil)
        #expect(fresh.director.grants.isEmpty && fresh.director.paused && fresh.director.events.isEmpty)
        #expect(!fresh.speech.listening)
        await reopened.close()
    }

    @Test("Scene changes during a copy keep the import in the original scene")
    func lateImport() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let project = try ProjectDocument.create(at: url, mode: .streaming)
        let desk = BroadcastDesk(document: project)
        let id = desk.selection
        let source = BroadcastSource(name: "Graphic", kind: .image, locator: "Media/Images/file.png")
        desk.addScene(.init(name: "Break"))
        desk.putSource(source, in: id)
        #expect(desk.edited.sources.isEmpty)
        #expect(desk.show.scenes.first?.sources == [source])
        desk.putSource(source.copy(), replacing: UUID(), in: id)
        #expect(desk.show.scenes.first?.sources == [source])
        await project.close()
    }

    @Test("An unreadable show is never replaced with an empty one")
    func invalidShow() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let created = try ProjectDocument.create(at: url, mode: .streaming)
        await created.close()
        var bad = BroadcastShow()
        bad.staged = [BroadcastSource(name: "Outside", kind: .image, locator: "../file.png")]
        try bad.save(to: url)
        let file = url.appending(path: "Broadcast.json")
        let data = try Data(contentsOf: file)
        let project = try ProjectDocument.open(url)
        let desk = BroadcastDesk(document: project)
        #expect(desk.loadFailure != nil)
        desk.start()
        #expect(!desk.running)
        await desk.close()
        #expect(try Data(contentsOf: file) == data)
        await project.close()
    }

    @Test("Prepared PNG and Remotion plates contain transparent and visible pixels", arguments: [false, true])
    func graphicAlpha(animated: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let project = try ProjectDocument.create(at: url, mode: .streaming)
        let graphic = try await BroadcastGraphics.prepare("Maya & Lee", animated: animated, in: project)
        let asset = project.storage.absoluteURL(for: graphic.locator)
        let image: CIImage
        if animated {
            let movie = try await BroadcastMovie(url: asset)
            #expect(abs(movie.duration - 1) < 0.04)
            let reader = try BroadcastMovie.Reader(movie)
            var frames = [CIImage]()
            while let frame = try reader.next() { frames.append(frame.image) }
            #expect(frames.count == 30)
            image = try #require(frames.last)
            #expect(alpha(try #require(frames.first), at: CGPoint(x: 100, y: 120)) == 0)
        } else {
            image = try #require(CIImage(contentsOf: asset))
        }
        #expect(alpha(image, at: CGPoint(x: 1, y: 1)) == 0)
        #expect(alpha(image, at: CGPoint(x: 100, y: 120)) > 200)
        await project.close()
    }

    private func alpha(_ image: CIImage, at point: CGPoint) -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(origin: point, size: CGSize(width: 1, height: 1)),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return pixel[3]
    }
}
