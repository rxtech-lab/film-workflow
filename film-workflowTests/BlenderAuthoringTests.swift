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

    @Test("A legacy sidecar stays usable offline and refreshes only preview data once")
    func legacyPreviews() async throws {
        let root = temporaryRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = try ProjectDocument.create(at: root.appending(path: "Film.rxfilmstudio"))
        let asset = ImportedAsset(name: "Pitstop", kind: .video, originalPath: "")
        let output = root.appending(path: "Draft.blend")
        try Data([1]).write(to: output)
        let camera = BlenderNode(name: "Camera", kind: .camera, pose: .init(lens: 36.123456789))
        let wheel = BlenderNode(name: "Wheel", kind: .mesh)
        let sign = BlenderNode(name: "Sign", kind: .text, text: "Pitstop")
        let price = BlenderNode(name: "Price", kind: .text, text: "01")
        let design = BlenderDesign(scene: scene, nodes: [camera, wheel, sign, price])
        try BlenderAuthoring.publish(output, design: design, to: asset, context: doc.container.mainContext)
        let source = try #require(asset.blenderSourceURL())
        let cache = source.deletingPathExtension().appendingPathExtension("json")
        let fingerprint = try #require(BlenderFingerprint(source))
        let legacy = BlenderDraft(design: design, fingerprint: fingerprint, previewVersion: nil)
        let original = try JSONEncoder().encode(legacy)
        try original.write(to: cache, options: .atomic)

        let offline = try await BlenderAuthoring.load(asset) { _, _, _ in throw BlenderFailure("Unavailable") }
        #expect(offline.design == design)
        #expect(try Data(contentsOf: cache) == original)

        var expected = design
        expected.nodes[0].orthoScale = 16
        expected.nodes[1].center = .init(y: 0.75)
        expected.nodes[1].dimensions = .init(x: 1, y: 1, z: 1)
        expected.nodes[1].preview = Data(repeating: 0, count: 72)
        expected.nodes[2].preview = Data(repeating: 0, count: 72)
        expected.nodes[2].previewText = sign.text
        var extracted = expected
        extracted.nodes[0].pose.lens = 36
        extracted.nodes[1].id = UUID()
        extracted.nodes[3].text = "02"
        extracted.nodes[3].previewText = "02"
        extracted.nodes[3].preview = Data(repeating: 0, count: 72)
        extracted.nodes.reverse()
        let upgraded = try await BlenderAuthoring.load(asset) { _, _, _ in extracted }
        #expect(upgraded.design == expected)
        let cached = try await BlenderAuthoring.load(asset) { _, _, _ in
            Issue.record("Unexpected second preview extraction")
            return extracted
        }
        #expect(cached.design == expected)
        #expect(BlenderFingerprint(source) == fingerprint)

        // An external save while extraction is running must invalidate even the fallback.
        try original.write(to: cache, options: .atomic)
        await #expect(throws: BlenderFailure.self) {
            try await BlenderAuthoring.load(asset) { _, _, _ in
                try Data([2]).write(to: source, options: .atomic)
                throw BlenderFailure("Unavailable")
            }
        }
        #expect(try Data(contentsOf: cache) == original)
        await doc.close()
    }

    @Test("Version 1 camera drafts recover missing zoom keys once and retain precise authored poses")
    func legacyCameraZoom() async throws {
        let root = temporaryRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = try ProjectDocument.create(at: root.appending(path: "Zoom.rxfilmstudio"))
        let asset = ImportedAsset(name: "Zoom", kind: .video, originalPath: "")
        let output = root.appending(path: "Draft.blend")
        try Data([1]).write(to: output)
        let camera = BlenderNode(name: "Camera", kind: .camera, keyframes: [
            .init(frame: 11, pose: .init(location: .init(x: 1.123456789))),
            .init(frame: 31, pose: .init(location: .init(x: 3.123456789)))
        ], orthoScale: 16)
        let design = BlenderDesign(scene: scene, nodes: [camera])
        try BlenderAuthoring.publish(output, design: design, to: asset, context: doc.container.mainContext)
        let source = try #require(asset.blenderSourceURL())
        let cache = source.deletingPathExtension().appendingPathExtension("json")
        let legacy = BlenderDraft(design: design, fingerprint: try #require(BlenderFingerprint(source)), previewVersion: 1)
        try JSONEncoder().encode(legacy).write(to: cache, options: .atomic)

        let fresh = BlenderNode(name: "Camera", kind: .camera, keyframes: [
            .init(frame: 11, pose: .init(orthoScale: 16)),
            .init(frame: 21, pose: .init(orthoScale: 8)),
            .init(frame: 31, pose: .init(orthoScale: 4))
        ], orthoScale: 16)
        let upgraded = try await BlenderAuthoring.load(asset) { _, _, _ in
            BlenderDesign(scene: scene, nodes: [fresh])
        }
        let restored = try #require(upgraded.design.nodes.first)
        #expect(restored.id == camera.id)
        #expect(restored.keyframes.map(\.frame) == [11, 21, 31])
        #expect(restored.pose(at: 21).location == camera.pose(at: 21).location)
        #expect(restored.pose(at: 21).orthoScale == 8)
        #expect(restored.pose(at: 26).orthoScale == 6)
        let cached = try await BlenderAuthoring.load(asset) { _, _, _ in
            Issue.record("Unexpected second camera extraction")
            return design
        }
        #expect(cached.design == upgraded.design)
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
