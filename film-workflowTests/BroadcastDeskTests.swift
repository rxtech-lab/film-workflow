@preconcurrency import AVFoundation
import CoreImage
import Foundation
import Testing
@testable import film_workflow

@Suite("Broadcast desk", .serialized)
@MainActor
struct BroadcastDeskTests {
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(condition())
    }

    @Test("Preview edits, director staging and saved program are independent")
    func programAndStaging() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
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
        #expect(desk.liveOverlays.isEmpty)
        desk.director.resume()
        desk.show.scenes.append(desk.edited.duplicate(named: "Highlights"))
        desk.director.set(.change, true)
        desk.update()
        desk.hear("Switch to Highlights")
        #expect(desk.edited.name == "Highlights" && desk.program == original)
        desk.director.set(.generate, true)
        desk.hear("Generate overlay Welcome")
        try await eventually { !desk.director.rendering }
        #expect(desk.currentLayer?.name == "Welcome" && desk.previewedGraphics.count == 1)
        #expect(desk.program == original && desk.liveOverlays.isEmpty)
        desk.hear("Hide overlay")
        #expect(desk.previewedGraphics.count == 1)
        desk.take()
        #expect(desk.program == desk.preview)
        desk.show.language = "zh_CN"
        desk.director.agent?.choose(.codex, model: "project-model")
        desk.show.output.destination = .custom
        desk.show.output.customURL = "rtmps://example.invalid/show"
        let saved = desk.show
        await project.close()
        let reopened = try ProjectDocument.open(url)
        let fresh = BroadcastDesk(document: reopened)
        #expect(fresh.loadFailure == nil)
        #expect(fresh.show == saved)
        #expect(!fresh.running && !fresh.outputs.isActive && fresh.liveOverlays.isEmpty)
        #expect(Set(fresh.director.grants.keys) == [.change, .generate])
        #expect(fresh.director.paused && fresh.director.events.isEmpty)
        #expect(fresh.director.ticket(.generate) == nil)
        #expect(fresh.director.agent?.backend == .codex)
        #expect(fresh.director.agent?.model(for: .codex) == "project-model")
        #expect(!fresh.speech.listening)
        await reopened.close()
    }

    @Test("Taking the same scene publishes exactly the graphics in Preview")
    func takePreviewGraphics() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
        defer { try? FileManager.default.removeItem(at: url) }
        let project = try ProjectDocument.create(at: url, mode: .streaming)
        let desk = BroadcastDesk(document: project)
        project.broadcastDesk = desk
        let path = try project.storage.saveImage(BroadcastGraphics.namePlate("Feed"), fileExtension: "png")
        let feed = BroadcastSource(name: "Feed", kind: .image, locator: path)
        desk.putSource(feed)
        desk.start()
        try await eventually { desk.ready(desk.edited) }
        desk.take()
        let scene = desk.edited

        // Move the first graphic above the second. Leave a third hidden.
        let first = feed.copy(), second = feed.copy(), unused = feed.copy()
        desk.stage(first, select: false)
        desk.stage(second, select: true)
        desk.stage(unused, select: false)
        desk.chooseLayer(first.id, staged: true)
        #expect(desk.previewGraphics == [first.id, second.id])
        desk.moveGraphics(from: IndexSet(integer: 2), to: 1)
        desk.setPreview(first.id, visible: false)
        desk.chooseLayer(first.id)
        #expect(desk.previewGraphics == [second.id])
        desk.setPreview(first.id, visible: true)
        let graphics = desk.previewedGraphics
        #expect(graphics.map(\.id) == [second.id, first.id])
        #expect(desk.program == scene)
        desk.take()
        #expect(desk.program.sources == [feed] + graphics)
        #expect(desk.liveOverlays == graphics)
        #expect(desk.show.lastCut == scene && desk.edited == scene)

        var moved = try #require(graphics.last)
        moved.frame.origin.y = 0.1
        moved.layerOpacity = 0.55
        moved.angle = 25
        desk.setLayer(moved)
        desk.hidePreview(second.id)
        #expect(desk.liveOverlays == graphics)
        desk.take()
        #expect(desk.liveOverlays == [moved])
        desk.save()
        let saved = try BroadcastShow.load(from: project.storage.packageURL)
        #expect(saved.staged == desk.show.staged && saved.staged[1] == moved)
        #expect(saved.lastCut == scene)

        // Grouping and separating preserve a mixed selection without affecting Program.
        desk.combine([moved.id, second.id], named: "Score")
        let group = try #require(desk.previewedGraphics.first)
        #expect(group.parts.filter(\.isVisible).map(\.id) == [moved.id])
        desk.separate(group.id)
        #expect(desk.previewedGraphics == [moved] && desk.liveOverlays == [moved])

        // A broken preview must not partially replace the program.
        let live = desk.program
        desk.editScene { $0.name = "New name" }
        desk.stage(.init(name: "Missing", kind: .image, locator: "Media/Images/missing.png"), select: true)
        #expect(!desk.canTake)
        desk.take()
        #expect(desk.program == live)
        desk.hidePreview()
        desk.take()
        #expect(desk.liveOverlays.isEmpty && desk.program == desk.edited)
        await project.close()
    }

    @Test func oldDirectOutputSettingsCannotChangeProgram() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
        defer { try? FileManager.default.removeItem(at: url) }
        let project = try ProjectDocument.create(at: url, mode: .streaming)
        var old = BroadcastShow()
        old.director = .init(permissions: ["create", "show", "publish", "generate", "change"], updatesStreamDirectly: true)
        try old.save(to: project.storage.packageURL)
        let desk = BroadcastDesk(document: project)
        #expect(Set(desk.director.grants.keys) == [.change, .generate])
        #expect(desk.show.director?.updatesStreamDirectly == false)
        #expect(desk.show.director?.permissions == ["generate", "change"])
        await project.close()
    }

    @Test func previewWorksBeforeFirstCutAndPreferencesStayInTheirProject() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
        defer { try? FileManager.default.removeItem(at: url) }
        let project = try ProjectDocument.create(at: url, mode: .streaming)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.set("codex", forKey: "broadcast.director.agent")
        defaults.set("prior-model", forKey: "broadcast.director.model.codex")
        defer { defaults.removeObject(forKey: "broadcast.director.agent"); defaults.removeObject(forKey: "broadcast.director.model.codex") }
        let desk = BroadcastDesk(document: project, agent: DirectorAgent(defaults: defaults))
        project.broadcastDesk = desk
        #expect(desk.director.grants.isEmpty)
        #expect(desk.director.agent?.model(for: .codex) == "prior-model")
        desk.director.agent?.choose(nil, model: "")
        desk.start()
        desk.director.set(.generate, true)
        desk.director.resume()
        desk.hear("Generate overlay Welcome")
        try await eventually { !desk.director.rendering }
        #expect(desk.previewGraphics.count == 1 && desk.currentLayer?.name == "Welcome")
        #expect(desk.show.lastCut == nil && desk.liveOverlays.isEmpty)
        desk.save()
        let restored = BroadcastDesk(document: project, agent: DirectorAgent(defaults: defaults))
        #expect(restored.director.agent?.backend == nil)
        #expect(DirectorAgent(defaults: defaults).backend == .codex)
        #expect(DirectorAgent(defaults: defaults).model(for: .codex) == "prior-model")
        await project.close()
    }

    @Test("Scene changes during a copy keep the import in the original scene")
    func lateImport() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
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
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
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

    @Test("Titles are live compositions with transparent and visible pixels", arguments: [false, true])
    func graphicAlpha(animated: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
        defer { try? FileManager.default.removeItem(at: url) }
        let project = try ProjectDocument.create(at: url, mode: .streaming)
        let graphic = try await BroadcastGraphics.prepare("Maya & Lee", animated: animated, in: project)
        #expect(graphic.kind == .motion && graphic.revision?.isEmpty == false)
        // Nothing is rendered to a movie before it can be shown.
        let renders = (try? FileManager.default.contentsOfDirectory(atPath: project.storage.remotionRendersDir.path)) ?? []
        #expect(renders.isEmpty)
        let motion = try await BroadcastMotion(folder: project.storage.absoluteURL(for: graphic.locator))
        #expect(abs(motion.duration - 3) < 0.001)
        let frames = try await motion.pictures(animated ? [0, 29] : [0])
        let image = try #require(frames.last)
        if animated { #expect(alpha(try #require(frames.first), at: CGPoint(x: 100, y: 120)) == 0) }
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
