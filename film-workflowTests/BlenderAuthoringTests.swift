import AppKit
import ScreenCaptureKit
import SwiftData
import SwiftUI
import Testing
import VideoEditorCore
@testable import film_workflow

@Suite("Blender footage and timeline", .serialized)
@MainActor
struct BlenderAuthoringTests {
    private var temporaryRoot: URL {
        let root = ProcessInfo.processInfo.environment["RXFILM_BLENDER_TEST_ROOT"].map { URL(filePath: $0) }
            ?? FileManager.default.temporaryDirectory
        return root.appending(path: UUID().uuidString)
    }

    private let scene = BlenderScene(name: "Scene", first: 11, last: 250, step: 2, fpsNumerator: 24,
                                     fpsDenominator: 1, width: 640, height: 360)

    @Test("The source frame follows the playhead, trim, step, speed and reversed exclusive out-point")
    func playhead() {
        var clip = Clip(source: ClipSource(id: "footage", kind: .video, displayName: "Studio"), start: 5,
                        duration: 2, inPoint: 1, playbackRate: 2)
        func frame(_ time: Double) -> Int {
            BlenderEditing.initialFrame(clip: clip, playhead: time, scene: scene, rendered: scene)
        }
        #expect(frame(0) == 35)
        #expect(frame(5.5) == 59)
        clip.isReversed = true
        #expect(frame(7) == 129)
        #expect(frame(5.5) == 105)
        #expect(frame(6.999) == 35)
    }

    @Test("Saving an imported scene publishes a private generation. A copied film resolves only its own source.")
    func managedMedia() async throws {
        let root = temporaryRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = try ProjectDocument.create(at: root.appending(path: "Original.rxfilmstudio"))
        let context = doc.container.mainContext
        let original = root.appending(path: "Source.blend")
        try Data([1]).write(to: original)
        let asset = try await MediaImporter.importCopy(url: original, kind: .video, name: "Original",
            groupID: nil, storage: doc.storage, context: context)
        let design = BlenderDesign.starter(scene: scene)
        let output = root.appending(path: "Draft.blend")
        try Data([2]).write(to: output)
        try BlenderAuthoring.publish(output, design: design, to: asset, context: context)
        let draft = try await BlenderAuthoring.load(asset)
        #expect(draft.design == design)
        #expect(try Data(contentsOf: original) == Data([1]))
        let copyURL = root.appending(path: "Copy.rxfilmstudio")
        await doc.close()
        try FileManager.default.copyItem(at: doc.packageURL, to: copyURL)
        let copy = try ProjectDocument.open(copyURL)
        let item = try #require(copy.container.mainContext.fetch(FetchDescriptor<ImportedAsset>()).first)
        let source = try #require(item.blenderSourceURL())
        #expect(copy.storage.containsBlenderFile(source))
        #expect(try Data(contentsOf: source) == Data([2]))
        try Data([3]).write(to: source, options: .atomic)
        await #expect(throws: BlenderFailure.self) { try await BlenderAuthoring.save(design, to: item, replacing: draft) }
        try item.linkBlenderSource(original)
        #expect(item.blenderLink?.managedSource == nil)
        #expect(item.blenderSourceURL()?.path == original.path)
        await copy.close()
    }

    @Test("Footage navigation prompts before losing edits and returns to the same clip")
    func navigation() async throws {
        let root = temporaryRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = try ProjectDocument.create(at: root.appending(path: "Film.rxfilmstudio"))
        let item = ImportedAsset(name: "Shot", kind: .video, originalPath: "")
        let output = root.appending(path: "Draft.blend")
        try Data([1]).write(to: output)
        try BlenderAuthoring.publish(output, design: .starter(scene: scene), to: item, context: doc.container.mainContext)
        let clip = Clip(source: item.clipSource, start: 0, duration: 2, inPoint: 1)
        let state = EditorWindowState()
        state.currentSequenceID = UUID()
        let editing = state.blenderEditing
        editing.open(item, in: state, clip: clip)
        try await wait { editing.busy == nil }
        let session = try #require(editing.session)
        #expect(session.frame == 35)
        session.toggleKeyframe()
        editing.back(to: state)
        #expect(editing.confirmExit)
        #expect(editing.session === session)
        editing.finishExit()
        #expect(editing.session == nil)
        #expect(state.selectedClipID == clip.id)
        #expect(state.viewerSelection?.id == state.currentSequenceID)
        await doc.close()
    }

    private func wait(seconds: Int = 10, until condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition(), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(condition())
    }
}

extension BlenderAuthoringTests {
    /// Opt in to a real editor window and renderer. Limit screenshots to the
    /// test process's own windows, including the Metal-backed scene view.
    private func capture(_ window: NSWindow, as name: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["BLENDER_UI_TEST_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(600))
        let content = try await SCShareableContent.currentProcess
        let scWindow = try #require(content.windows.first { $0.windowID == window.windowNumber })
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: path).appending(path: name + ".png"))
    }

    private func doubleClickFirstClip(in window: NSWindow, host: NSView) async throws {
        func timeline(_ view: NSView) -> NSView? {
            if let split = view as? NSSplitView, !split.isVertical, split.arrangedSubviews.count == 2 {
                return split.arrangedSubviews.last
            }
            return view.subviews.lazy.compactMap(timeline).first
        }
        let panel = try #require(timeline(host))
        let rect = panel.convert(panel.bounds, to: nil)
        // Aim at the title, clear of both trim handles and the audio strip.
        let point = NSPoint(x: rect.minX + 352, y: rect.maxY - 85)
        for count in 1...2 {
            if count == 2 { try await Task.sleep(for: .milliseconds(60)) }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0))
                window.sendEvent(event)
            }
        }
    }

    @Test("Double-click a real Blender clip, animate its camera, save, then return to the same cut",
          .enabled(if: ProcessInfo.processInfo.environment["BLENDER_AUTHORING_UI_TEST"] == "1"))
    func editorWorkflow() async throws {
        let root = temporaryRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = try ProjectDocument.create(at: root.appending(path: "Studio.rxfilmstudio"))
        let context = doc.container.mainContext
        let sequence = SequenceProject(name: "Opening")
        sequence.timelinePixelsPerSecond = 260
        context.insert(sequence)
        let shot = BlenderScene(name: "Scene", first: 1, last: 24, step: 1, fpsNumerator: 12, fpsDenominator: 1,
                                width: 320, height: 180)
        var design = BlenderDesign.starter(scene: shot)
        design.nodes[0].keyframes = [.init(frame: 1, pose: .init()), .init(frame: 24, pose: .init(rotation: .init(z: 90)))]
        design.nodes.append(.init(name: "Sphere", kind: .sphere,
            pose: .init(location: .init(x: -1.7, y: -1.3, z: -0.18), scale: .init(x: 0.82, y: 0.82, z: 0.82)),
            color: "#FF855A"))
        design.nodes.append(.init(name: "Cone", kind: .cone,
            pose: .init(location: .init(x: 1.8, y: 1.25), scale: .init(x: 0.8, y: 0.8, z: 1)), color: "#27C8AB"))
        design.nodes.append(.init(name: "Floor", kind: .plane,
            pose: .init(location: .init(z: -1.01), scale: .init(x: 12, y: 12, z: 1)), color: "#414455"))
        let asset = try await BlenderAuthoring.create(name: "Shapes in Motion", design: design, context: context)
        let workspace = doc.blender
        let installation = try #require(BlenderInstallationService.shared.installation)
        try workspace.startRender(asset, installation: installation)
        try await wait(seconds: 120) { workspace.job == nil }
        try #require(asset.canDrag, "\(workspace.error ?? "Missing render")")
        let movie = try #require(asset.resolveURL())
        let clip = Clip(source: asset.clipSource, start: 0, duration: 2, sourceDuration: 2)
        sequence.timeline = Timeline(width: 1920, height: 1080, fps: 30, tracks: [Track(kind: .video, name: "V1", clips: [clip])])
        try context.save()
        doc.setPanelSizes([310, 790, 340], for: .editorColumns)
        doc.setPanelSizes([586, 320], for: .editorRows)
        doc.setFootageBrowserVisible(false)
        doc.setEffectsBrowserVisible(false)
        let state = EditorWindowState()
        state.select(sequence.libraryItemID)
        let editor = EditorWindowView(document: doc, state: state)
            .modelContainer(doc.container)
            .environment(\.projectDocument, doc)
            .environment(\.projectStorage, doc.storage)
            .environment(AgentController.shared)
        let host = NSHostingView(rootView: editor)
        let size = NSSize(width: 1440, height: 906)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(size)
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { workspace.cancel(); window.close() }
        try await Task.sleep(for: .seconds(1))
        let editing = state.blenderEditing
        editing.newScene(groupID: nil)
        try await wait { window.attachedSheet != nil }
        try await capture(window, as: "creation")
        editing.creation = nil
        try await wait { window.attachedSheet == nil }
        window.makeKeyAndOrderFront(nil)
        try await capture(window, as: "sequence")
        try await doubleClickFirstClip(in: window, host: host)
        try await Task.sleep(for: .milliseconds(300))
        try await wait { editing.busy == nil }
        try #require(editing.session != nil, "Clip selected: \(state.selectedClipID == clip.id), playhead: \(state.playhead), error: \(editing.error ?? "none")")
        #expect(editing.clipID == clip.id)
        let session = try #require(editing.session)
        session.seek(12)
        try await capture(window, as: "orbit")
        let camera = try #require(session.camera)
        session.selection = camera.id
        session.cameraView = true
        session.seek(1)
        session.toggleKeyframe()
        session.seek(24)
        session.updatePose(camera.id) { $0.lens = 42 }
        session.seek(12)
        try await capture(window, as: "camera")
        editing.save()
        try await wait(seconds: 60) { editing.busy == nil }
        #expect(editing.error == nil)
        #expect(!session.isDirty)
        #expect(asset.resolveURL() == movie)
        #expect(asset.blenderLink?.needsRender == true)
        let saved = try await BlenderAuthoring.load(asset)
        #expect(saved.design.nodes.first { $0.kind == .camera }?.keyframes.last?.pose.lens == 42)
        editing.back(to: state)
        #expect(state.selectedClipID == clip.id)
        #expect(sequence.timeline.allClips.first == clip)
        await doc.close()
    }
}
