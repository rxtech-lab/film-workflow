import AppKit
import Metal
import ScreenCaptureKit
import SwiftData
import SwiftUI
import VideoEditorCore
import XCTest
import simd
@testable import film_workflow

@MainActor
final class RealityFilmTests: XCTestCase {
    private var package: URL {
        let root = ProcessInfo.processInfo.environment["RXFILM_BLENDER_TEST_ROOT"].map { URL(filePath: $0) }
            ?? FileManager.default.temporaryDirectory
        return root.appending(path: "\(UUID()).rxfilmstudio")
    }

    func testPresetAnimation() throws {
        let wide = RealityFilm(width: 4096, height: 64, fps: 30)
        try wide.editableDesign().validate()
        for subject in RealityFilm.Subject.allCases {
            let preset = RealityFilm(subject: subject, turns: -2, width: 1080, height: 1920, fps: 24, seconds: 2)
            let design = preset.editableDesign()
            try design.validate()
            XCTAssertEqual(design.scene.frameCount, 48)
            XCTAssertEqual(design.nodes.filter { $0.kind == .camera }.count, 1)
            let objects = design.nodes.filter { $0.kind != .camera && $0.kind != .light }
            XCTAssertEqual(objects.count, subject == .cube ? 1 : subject == .orbit ? 13 : 10)
            for node in objects {
                XCTAssertEqual(node.keyframes.map(\.frame), [1, 48])
                // Frame 13 is one quarter of the way through the two-turn loop.
                XCTAssertEqual(node.pose(at: 13).rotation.z - node.pose(at: 1).rotation.z, -180, accuracy: 1e-6)
            }
        }
    }

    func testLegacyTakeAndStaleSave() async throws {
        let url = package
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let context = document.container.mainContext
        let preset = RealityFilm(subject: .cube, width: 320, height: 180, fps: 12)
        let metadata = try JSONEncoder().encode(preset)
        let asset = ImportedAsset(name: "Cube", kind: .video, originalPath: "cube.mov")
        asset.captureMetadata = metadata
        asset.relativePath = "Media/Imported/cube.mov"
        context.insert(asset)
        try context.save()

        let original = try RealityFilmAuthoring.load(asset)
        XCTAssertTrue(original.rendered)
        XCTAssertEqual(asset.captureMetadata, metadata)
        var edit = original.realityKit
        edit.nodes[0].name = "Edited Cube"
        let revision = try await RealityFilmAuthoring.save(edit, to: asset, replacing: original.revision)
        XCTAssertNotEqual(revision, original.revision)
        do {
            _ = try await RealityFilmAuthoring.save(original.realityKit, to: asset, replacing: original.revision)
            XCTFail("A stale editor overwrote the new scene.")
        } catch is BlenderFailure {}
        XCTAssertEqual(try RealityFilmAuthoring.load(asset).realityKit, edit)
        XCTAssertEqual(asset.relativePath, "Media/Imported/cube.mov")
        XCTAssertTrue(asset.realityNeedsRender)
        await document.close()
    }

    func testEditRenderAndReopen() async throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil, "RealityKit requires Metal.")
        let url = package
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let context = document.container.mainContext
        let preset = RealityFilm(finish: .ocean, width: 640, height: 360, fps: 12, seconds: 1)
        let asset = try await RealityFilmAuthoring.create(name: " Orbit ", scene: preset, groupID: nil, context: context)
        XCTAssertEqual(asset.name, "Orbit")
        XCTAssertTrue(asset.is3DFilm && !asset.isBlender)
        let row = try XCTUnwrap(LibraryIndex(imported: [asset]).rows().first)
        XCTAssertTrue(row.is3DFilm)
        XCTAssertEqual(row.id.kind, .imported)
        XCTAssertNil(row.dragItem)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SequenceProject>()), 0)
        XCTAssertNil(asset.resolveURL())
        XCTAssertFalse(asset.canDrag)
        XCTAssertTrue(asset.makeLibPreviewSource().canScrub)
        let revision = try XCTUnwrap(asset.realityDraft?.revision)
        try await render(asset, in: document)
        XCTAssertEqual(asset.realityDraft?.revision, revision)
        let movie = try XCTUnwrap(asset.relativePath)
        let clip = Clip(source: asset.clipSource, start: 0, duration: 0.5, inPoint: 0.25)
        let sequence = SequenceProject(name: "Opening")
        context.insert(sequence)
        sequence.timeline = Timeline(width: 640, height: 360, fps: 12, tracks: [Track(kind: .video, name: "V1", clips: [clip])])
        try context.save()

        let state = EditorWindowState()
        state.select(sequence.libraryItemID)
        let editing = state.blenderEditing
        editing.open(asset, in: state, clip: clip)
        try await wait { editing.busy == nil }
        let session = try XCTUnwrap(editing.session, editing.error ?? "Missing editor")
        XCTAssertTrue(session.usesRealityKit)
        XCTAssertEqual(session.frame, 4)
        XCTAssertNotNil(session.currentRender)
        session.cameraView = true
        session.toggleCameraKeyframe()
        session.seek(10)
        session.moveCamera([.forward, .turnLeft], duration: 0.1)
        XCTAssertEqual(session.camera?.keyframes.map(\.frame), [4, 10])
        XCTAssertNil(session.currentRender)
        editing.save()
        try await wait { editing.busy == nil }
        XCTAssertNil(editing.error)
        XCTAssertFalse(session.isDirty)
        XCTAssertNotEqual(session.realityRevision, revision)
        XCTAssertTrue(asset.canDrag && asset.realityNeedsRender)
        XCTAssertEqual(asset.relativePath, movie)
        editing.back(to: state)
        XCTAssertEqual(state.selectedClipID, clip.id)
        let closed = await document.close()
        XCTAssertTrue(closed)

        let reopened = try ProjectDocument.open(url)
        let reader = reopened.container.mainContext
        let saved = try XCTUnwrap(reader.fetch(FetchDescriptor<SequenceProject>()).first)
        let restoredClip = try XCTUnwrap(saved.timeline.allClips.first)
        XCTAssertEqual(restoredClip, clip)
        let restored = try XCTUnwrap(BlenderWorkspace.linkedAsset(for: restoredClip.source, in: reader))
        XCTAssertTrue(restored.canDrag && restored.realityNeedsRender)
        XCTAssertEqual(restored.relativePath, movie)
        let next = EditorWindowState()
        next.select(saved.libraryItemID)
        next.blenderEditing.open(restored, in: next, clip: restoredClip)
        try await wait { next.blenderEditing.busy == nil }
        let editor = try XCTUnwrap(next.blenderEditing.session)
        XCTAssertEqual(editor.design, session.design)
        XCTAssertEqual(editor.realityRevision, session.realityRevision)
        XCTAssertNil(editor.currentRender)
        try await render(restored, in: reopened)
        XCTAssertNotEqual(restored.relativePath, movie)
        XCTAssertNotNil(editor.currentRender)
        editor.cameraView = true
        editor.seek(7)
        editor.selection = editor.camera?.id
        try await captureEditor(reopened, state: next)
        await reopened.close()
    }

    func testRefreshPreservesSelectionAndProtectsLocalEdits() async throws {
        let url = package
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let preset = RealityFilm(subject: .cube, width: 320, height: 180, fps: 12)
        let asset = try await RealityFilmAuthoring.create(name: "Cube", scene: preset, groupID: nil,
                                                         context: document.container.mainContext)
        let first = EditorWindowState(), second = EditorWindowState()
        let writer = first.blenderEditing, reader = second.blenderEditing
        writer.open(asset, in: first)
        reader.open(asset, in: second)
        try await wait { writer.busy == nil && reader.busy == nil }
        let edit = try XCTUnwrap(writer.session)
        let initial = try XCTUnwrap(reader.session)
        let revision = try XCTUnwrap(reader.cleanRevision)
        initial.seek(7)
        initial.cameraView = true
        initial.selection = try XCTUnwrap(initial.camera?.id)
        edit.toggleKeyframe()
        writer.save()
        try await wait { writer.busy == nil }
        XCTAssertNil(writer.error)
        XCTAssertNotEqual(reader.cleanRevision, revision)
        await reader.refreshIfNeeded()
        let refreshed = try XCTUnwrap(reader.session)
        XCTAssertEqual(refreshed.design, edit.design)
        XCTAssertEqual(refreshed.frame, 7)
        XCTAssertEqual(refreshed.selection, initial.selection)
        XCTAssertTrue(refreshed.cameraView)

        refreshed.toggleCameraKeyframe()
        let local = refreshed.design
        edit.seek(5)
        edit.toggleKeyframe()
        writer.save()
        try await wait { writer.busy == nil }
        XCTAssertNil(writer.error)
        await reader.refreshIfNeeded()
        XCTAssertTrue(reader.session === refreshed)
        XCTAssertEqual(reader.session?.design, local)
        reader.save()
        try await wait { reader.busy == nil }
        XCTAssertNotNil(reader.error)
        XCTAssertTrue(refreshed.isDirty)
        XCTAssertEqual(asset.realityDraft?.realityKit, edit.design)
        await document.close()
    }

    func testLibraryRenderSavesEditsAndPublishesOnlyVerifiedMovies() async throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil, "RealityKit requires Metal.")
        let url = package
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let preset = RealityFilm(subject: .cube, width: 320, height: 180, fps: 12, seconds: 1)
        let asset = try await RealityFilmAuthoring.create(name: "Cube", scene: preset, groupID: nil,
                                                         context: document.container.mainContext)
        let id = UUID()
        var observedProgress = false
        try await RealityFilmAuthoring.render(asset, id: id, preview: { _ in }) { _ in
            observedProgress = true
            XCTAssertNil(asset.relativePath)
            let files = FilmMediaStaging.files(at: document.storage.packageURL)
            XCTAssertFalse(files.keys.contains { $0.hasSuffix(".mov") })
        }
        XCTAssertTrue(observedProgress)
        let original = try XCTUnwrap(asset.relativePath)
        XCTAssertNotNil(FilmMediaStaging.files(at: document.storage.packageURL)[original])
        let state = EditorWindowState()
        let editing = state.blenderEditing
        editing.open(asset, in: state)
        try await wait { editing.busy == nil }
        let scene = try XCTUnwrap(editing.session)
        scene.seek(6)
        scene.toggleKeyframe()
        XCTAssertTrue(scene.isDirty)
        let workspace = document.blender
        workspace.perform(.render, on: asset, editing: editing)
        try await wait { editing.busy == nil && workspace.job == nil }
        XCTAssertNil(workspace.error)
        XCTAssertNil(editing.error)
        XCTAssertFalse(scene.isDirty)
        XCTAssertEqual(asset.realityDraft?.realityKit, scene.design)
        XCTAssertNotEqual(asset.relativePath, original)
        XCTAssertNotNil(scene.currentRender)
        await document.close()
    }

    func testLensSamplesCoverTheAperture() {
        let count = RealityFilmGraph.samples
        let points = (0..<count).map { RealityFilmGraph.lensPoint($0, of: count) }
        XCTAssertEqual(Set(points).count, count)
        XCTAssertTrue(points.allSatisfy { simd_length($0) <= 1 })
        XCTAssertLessThan(simd_length(points.reduce(.zero, +) / Double(count)), 0.05)
        // The first half of the shutter must not see only one side of the lens.
        XCTAssertLessThan(simd_length(points.prefix(count / 2).reduce(.zero, +) / Double(count / 2)), 0.1)
    }

    /// Two cubes at depths 5 and 15 in front of a level camera.
    private func opticsDesign(width: Int = 640, height: Int = 360) -> BlenderDesign {
        let scene = BlenderScene(name: "Scene", first: 1, last: 12, step: 1, fpsNumerator: 12, fpsDenominator: 1,
                                 width: width, height: height)
        let side = BlenderVector(x: 0.5, y: 0.01, z: 0.5)
        return BlenderDesign(scene: scene, nodes: [
            .init(name: "Near", kind: .cube, pose: .init(location: .init(x: -0.7), scale: side), color: "#FFFFFF"),
            .init(name: "Far", kind: .cube, pose: .init(location: .init(x: 2.1, y: 10), scale: .init(x: 1.5, y: 0.01, z: 1.5)),
                  color: "#FFFFFF"),
            .init(name: "Camera", kind: .camera, pose: .init(location: .init(y: -5), rotation: .init(x: 90), lens: 100)),
            .init(name: "Near Light", kind: .light, pose: .init(location: .init(x: -0.7, y: -4), energy: 900), color: "#FFFFFF"),
            .init(name: "Far Light", kind: .light, pose: .init(location: .init(x: 2.1, y: 4), energy: 1800), color: "#FFFFFF"),
        ])
    }

    private func render(_ design: BlenderDesign, frame: Int = 6, name: String) async throws -> NSBitmapImageRep {
        let renderer = try RealityFilmRenderer(design: design)
        let fraction = (Double(frame - design.scene.first) + 0.5) / Double(design.scene.frameCount)
        let image = try await renderer.preview(at: fraction)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(image))
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return bitmap
    }

    /// The steepest step between neighboring pixels on the middle row of each half.
    private func edges(_ image: NSBitmapImageRep) -> (left: Double, right: Double) {
        let row = (0..<image.pixelsWide).map { Double(image.colorAt(x: $0, y: image.pixelsHigh / 2)?.greenComponent ?? 0) }
        let steps = zip(row, row.dropFirst()).map { abs($0 - $1) }
        return (steps[..<(steps.count / 2)].max() ?? 0, steps[(steps.count / 2)...].max() ?? 0)
    }

    func testApertureBlursOutsideTheFocalPlane() async throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil, "RealityKit requires Metal.")
        for (width, height) in [(640, 360), (480, 640)] {
            var design = opticsDesign(width: width, height: height)
            let sharp = edges(try await render(design, name: "sharp-\(width)"))
            XCTAssertGreaterThan(min(sharp.left, sharp.right), 0.2)
            design.nodes[2].pose.aperture = 0.7
            design.nodes[2].pose.focusDistance = 5
            let near = edges(try await render(design, name: "focus-near-\(width)"))
            XCTAssertGreaterThan(near.left, sharp.left * 0.8)
            XCTAssertLessThan(near.right, sharp.right * 0.5)
            design.nodes[2].pose.focusDistance = 15
            let far = edges(try await render(design, name: "focus-far-\(width)"))
            XCTAssertLessThan(far.left, sharp.left * 0.5)
            XCTAssertGreaterThan(far.right, sharp.right * 0.8)
            // Stopping down brings both back into focus.
            design.nodes[2].pose.aperture = 64
            let small = edges(try await render(design, name: "f64-\(width)"))
            XCTAssertGreaterThan(small.left, sharp.left * 0.8)
            XCTAssertGreaterThan(small.right, sharp.right * 0.8)
        }
    }

    func testShutterBlursOnlyMotion() async throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil, "RealityKit requires Metal.")
        var design = opticsDesign()
        var end = design.nodes[0].pose
        end.location.x -= 0.6
        design.nodes[0].keyframes = [.init(frame: 1, pose: design.nodes[0].pose), .init(frame: 12, pose: end)]
        let sharp = edges(try await render(design, name: "shutter-off"))
        design.shutterSpeed = 1.0 / 12
        let blurred = edges(try await render(design, name: "shutter-on"))
        XCTAssertLessThan(blurred.left, sharp.left * 0.5)
        XCTAssertGreaterThan(blurred.right, sharp.right * 0.8)
        // Averaging in linear light keeps the exposure of an unblurred surface.
        let still = opticsDesign()
        var open = still
        open.nodes[2].pose.aperture = 64
        open.nodes[2].pose.focusDistance = 5
        let a = try await render(still, name: "exposure"), b = try await render(open, name: "exposure-averaged")
        for x in stride(from: 20, to: 640, by: 40) {
            let expected = try XCTUnwrap(a.colorAt(x: x, y: 180)), actual = try XCTUnwrap(b.colorAt(x: x, y: 180))
            XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.02, "x \(x)")
        }
    }

    func testCameraOpticsRenderAndPlayBack() async throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil, "RealityKit requires Metal.")
        let url = package
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let preset = RealityFilm(width: 640, height: 360, fps: 12, seconds: 1)
        let asset = try await RealityFilmAuthoring.create(name: "Orbit", scene: preset, groupID: nil,
                                                         context: document.container.mainContext)
        let state = EditorWindowState()
        let editing = state.blenderEditing
        editing.open(asset, in: state)
        try await wait { editing.busy == nil }
        let session = try XCTUnwrap(editing.session)
        XCTAssertNil(session.currentRender)
        session.cameraView = true
        session.setAperture(0.7)
        session.setFocusDistance(4.3)
        session.setShutterSpeed(1.0 / 24)
        editing.save()
        try await wait { editing.busy == nil }
        XCTAssertNil(session.currentRender)
        try await render(asset, in: document)
        XCTAssertEqual(asset.realityDraft?.realityKit.shutterSpeed, 1.0 / 24)
        XCTAssertEqual(session.camera?.pose.aperture, 0.7)
        let movie = try XCTUnwrap(session.currentRender)
        XCTAssertEqual(movie.url, asset.resolveURL())
        session.seek(4)
        XCTAssertEqual(session.cameraFrame, .init(url: movie.url, time: session.design.scene.presentationTime(sample: 3)))
        session.setAperture(nil)
        XCTAssertNil(session.currentRender)
        session.undo()
        XCTAssertEqual(session.currentRender?.url, movie.url)
        try await captureEditor(document, state: state)
        await document.close()
    }

    private func wait(until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertTrue(ready())
    }

    private func render(_ asset: ImportedAsset, in document: ProjectDocument) async throws {
        let workspace = document.blender
        workspace.perform(.render, on: asset)
        XCTAssertEqual(workspace.job?.asset.id, asset.id)
        try await wait { workspace.job == nil }
        XCTAssertNil(workspace.error)
        XCTAssertTrue(asset.canDrag && !asset.realityNeedsRender)
    }

    private func captureEditor(_ document: ProjectDocument, state: EditorWindowState) async throws {
        document.setPanelSizes([310, 790, 340], for: .editorColumns)
        document.setPanelSizes([586, 320], for: .editorRows)
        document.setFootageBrowserVisible(false)
        document.setEffectsBrowserVisible(false)
        let editor = EditorWindowView(document: document, state: state)
            .modelContainer(document.container)
            .environment(\.projectDocument, document)
            .environment(\.projectStorage, document.storage)
            .environment(AgentController.shared)
        let size = NSSize(width: 1440, height: 906)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: editor)
        window.setContentSize(size)
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))
        // Include Metal-backed layers, capturing only the editor window owned by this test.
        let content = try await SCShareableContent.currentProcess
        let target = try XCTUnwrap(content.windows.first { $0.windowID == window.windowNumber })
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * window.backingScaleFactor)
        config.height = Int(window.frame.height * window.backingScaleFactor)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target),
                                                               configuration: config)
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "realityEditor"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCreationSheet() async throws {
        for engine in [BlenderCreationSheet.Engine.blender, .realityKit] {
            let sheet = BlenderCreationSheet(sequence: nil, groupID: nil, engine: engine) { _ in }
            let host = NSHostingView(rootView: sheet.background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            window.orderBack(nil)
            try await Task.sleep(for: .seconds(1))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.bounds.height, 450)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                          uniformTypeIdentifier: "public.png")
            attachment.name = String(describing: engine)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
